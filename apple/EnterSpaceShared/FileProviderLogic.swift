//
//  FileProviderLogic.swift
//  EnterSpaceShared
//
//  The pure decisions behind the File Provider extension (EnterSpaceFiles):
//  identifier ↔ path mapping, which names are never synced, which remotes an
//  item may reach, how a create or a modify is routed, enumeration paging and
//  sync anchors, error classification, and the small caches the extension
//  keeps between calls (items, renames, local dates).
//
//  Lives in Shared (compiled into the app and the File Provider extension,
//  not tvOS) so the decisions are unit-testable without the extension, the
//  same pattern as FolderChangeLogic. Only Foundation and UTType here: the
//  extension maps these answers to FileProvider types.
//

import Foundation
import UniformTypeIdentifiers
import FileProvider

nonisolated enum FileProviderLogic {

    // MARK: - Domain health (the Files "paused" state)

    /// Whether enough time has passed to tell the system "all is well" again.
    /// Every successful operation wants to say so, and each call is a system event,
    /// so they share one throttle.
    static func healthySignalDue(last: Date, now: Date, minInterval: TimeInterval) -> Bool {
        now.timeIntervalSince(last) >= minInterval
    }

    /// One line per domain-level error the extension reported, newest last, capped.
    /// These are the errors that put the whole Files location on "Paused", so a
    /// record of which call site raised each one is how a stuck state gets diagnosed.
    static func appendDomainErrorLog(_ existing: [String], code: Int, site: String, now: Date, cap: Int = 40, level: String = "domain") -> [String] {
        var lines = existing
        lines.append("\(ISO8601DateFormatter().string(from: now)) code=\(code) level=\(level) site=\(site)")
        if lines.count > cap { lines.removeFirst(lines.count - cap) }
        return lines
    }

    /// What reading locked storage is answered with.
    ///
    /// Only `notAuthenticated` makes the Files app offer its button, which leads
    /// to the screen that opens Enter Space. It is a domain-level error, which
    /// the system holds until it is resolved, so it is kept for someone looking
    /// at the locked storage: the sync system's own checks of it must not pause
    /// every other remote. Everything else is "unreachable", which refuses
    /// without that.
    ///
    /// Judged by `isSystemRequest`. `isFileViewerRequest` is for the Finder and
    /// its helpers: going by it, someone in the Files app got no button.
    static func lockedReadErrorCode(askedBySystem: Bool, canPrompt: Bool) -> NSFileProviderError.Code {
        !askedBySystem && canPrompt ? .notAuthenticated : .serverUnreachable
    }

    /// Only these two are real, standing, domain-level conditions (not signed in /
    /// no subscription, out of space). They pause the Files location until resolved.
    /// Everything else (network down, remote timed out, an upload failed) is
    /// transient and is reported against the single operation instead.
    static func isDomainLevel(_ code: NSFileProviderError.Code) -> Bool {
        code == .notAuthenticated || code == .insufficientQuota
    }

    /// Whether the extension may serve Files. The app writes the subscription flag
    /// from the main process; it is briefly false or absent while StoreKit or the
    /// Keychain is slow, and a domain-level `notAuthenticated` on every enumeration
    /// in that window left Files on "Paused" for minutes. A recent confirmation by the
    /// app therefore wins over a flag that is currently not true. A real lapse still
    /// blocks once the last confirmation is older than `grace`.
    static func subscriptionGateAllows(flag: Bool?, lastActive: Date?, now: Date,
                                       grace: TimeInterval = subscriptionGateGrace) -> Bool {
        if flag == true { return true }
        guard let lastActive else { return false }
        let age = now.timeIntervalSince(lastActive)
        return age >= 0 && age < grace
    }
    static let subscriptionGateGrace: TimeInterval = 24 * 3600
    static let subscriptionLastActiveKey = "EnterSpace_SubscriptionLastActiveAt"

    /// The transient codes that used to be raised as domain-level errors.
    static func isTransient(_ code: NSFileProviderError.Code) -> Bool {
        code == .serverUnreachable || code == .cannotSynchronize
    }

    /// Item-level, retryable stand-in for serverUnreachable / cannotSynchronize.
    /// A URL-domain error fails (and is retried by) the one operation; it does not
    /// put the whole Files location on "Paused" the way a File Provider-domain one can.
    static func transientItemError(underlying: Error?, timedOut: Bool = false) -> NSError {
        var info: [String: Any] = [:]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: NSURLErrorDomain,
                       code: timedOut ? NSURLErrorTimedOut : NSURLErrorNotConnectedToInternet,
                       userInfo: info)
    }

    /// Remotes whose listing failed with an authentication error (revoked or expired
    /// sign-in), by remote name -> time. The app shows "Re-authorize <remote>" from this.
    static func recordRemoteAuthFailure(_ existing: [String: String], remote: String, now: Date) -> [String: String] {
        var out = existing
        out[remote] = ISO8601DateFormatter().string(from: now)
        return out
    }

    /// Keep only the function name of a call site ("createItem(basedOn:...)" -> "createItem").
    static func redactedSite(_ site: String) -> String {
        String(site.prefix(while: { $0 != "(" && $0 != " " }).prefix(48))
    }

    /// Per-operation "last success" record, throttled so a listing storm doesn't
    /// rewrite the defaults on every call.
    static func recordSuccess(_ existing: [String: String], op: String, now: Date, minInterval: TimeInterval = 15) -> [String: String]? {
        let key = redactedSite(op)
        let fmt = ISO8601DateFormatter()
        if let prev = existing[key], let d = fmt.date(from: prev), now.timeIntervalSince(d) < minInterval { return nil }
        var out = existing
        out[key] = fmt.string(from: now)
        return out
    }

    /// The plain-text Files diagnostics report. No secrets, tokens, remote names,
    /// file names or paths: only call-site function names, codes and times.
    static func diagnosticsReport(domainErrors: [String], lastSuccess: [String: String], domainState: String,
                                  appVersion: String, build: String, osVersion: String, generated: Date,
                                  remotesNeedingSignIn: Int = 0) -> String {
        var out = ["Enter Space - Files diagnostics",
                   "Generated: \(ISO8601DateFormatter().string(from: generated))",
                   "App: \(appVersion) (\(build))",
                   "OS: \(osVersion)",
                   "", "Domain state: \(domainState)",
                   "Remotes needing sign-in again: \(remotesNeedingSignIn)", "",
                   "Domain errors raised (last \(domainErrors.count) of 40):"]
        out += domainErrors.isEmpty ? ["  none"] : domainErrors.map { "  " + sanitizeLine($0) }
        out += ["", "Last successful operations:"]
        out += lastSuccess.isEmpty ? ["  none recorded"] : lastSuccess.sorted { $0.key < $1.key }.map { "  \($0.key): \($0.value)" }
        return out.joined(separator: "\n") + "\n"
    }

    /// Defence in depth: drop anything from a stored line that isn't a plain token,
    /// so a path or name that ever slipped into a log line cannot be exported.
    static func sanitizeLine(_ line: String) -> String {
        line.split(separator: " ").map { tok -> String in
            let t = String(tok)
            if t.contains("/") || t.contains("@") { return "<redacted>" }
            if t.hasPrefix("site=") { return "site=" + redactedSite(String(t.dropFirst(5))) }
            return t
        }.joined(separator: " ")
    }


    // MARK: - Names

    /// Document types stored as a folder on disk (and on the service) but shown as one file.
    static let packageExtensions: Set<String> = ["pages", "key", "numbers", "rtfd", "app", "bundle", "framework", "xcodeproj", "xcworkspace", "playground"]

    static func isPackageName(_ name: String) -> Bool {
        packageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Enter Space's own bookkeeping files on the remote (file-lock markers).
    /// Never listed, fetched, created, modified or deleted through the system.
    static func isInternalFile(_ name: String) -> Bool {
        name.hasSuffix(".enterspace-lock")
    }

    /// Files the system creates locally that are never uploaded (and our own
    /// lock markers). A create for one is acknowledged without an upload.
    static func isIgnoredForUpload(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == ".localized" || name == "Icon\r" || isInternalFile(name)
    }

    /// A path INSIDE a package (`a.pages/Data/x`): packages are atomic on the
    /// remote, so their members are never fetched, created, modified or deleted
    /// one by one.
    static func isInsidePackage(_ identifier: String) -> Bool {
        let lowered = identifier.lowercased()
        return packageExtensions.contains { lowered.contains(".\($0)/") }
    }

    /// The name shown for an identifier: its last component, without the
    /// `__device_<uuid>__` prefix device-scoped remotes carry.
    static func displayName(of identifier: String) -> String {
        stripDevicePrefix(String(identifier.split(separator: "/").last ?? ""))
    }

    /// `__device_<uuid>__<name>` → `<name>`; anything else unchanged.
    static func stripDevicePrefix(_ name: String) -> String {
        let marker = "__device_"
        guard name.hasPrefix(marker) else { return name }
        let searchStart = name.index(name.startIndex, offsetBy: marker.count)
        guard let closing = name.range(of: "__", range: searchStart..<name.endIndex) else { return name }
        return String(name[closing.upperBound...])
    }

    // MARK: - Identifiers and paths
    //
    // Identifiers are `<remote>/<path>`. The system's own containers (root,
    // working set, trash) are handled by the caller before any of these.

    /// The parent's identifier, or nil when the parent is the root container
    /// (a remote, or anything with no `/`).
    static func parentIdentifier(of identifier: String) -> String? {
        let parts = identifier.split(separator: "/").dropLast()
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// A child's identifier extends its container's OWN identifier byte for
    /// byte (fileproviderd matches parents exactly; an NFC-rebuilt path orphaned
    /// the children of decomposed-name folders).
    static func childIdentifier(container: String, name: String) -> String {
        "\(container)/\(name)"
    }

    /// `remote/a/b` → ("remote", "a/b"); `remote` → ("remote", ""). Nil for "".
    static func splitIdentifier(_ identifier: String) -> (remote: String, path: String)? {
        let components = identifier.split(separator: "/", maxSplits: 1)
        guard let first = components.first else { return nil }
        return (String(first), components.count > 1 ? String(components[1]) : "")
    }

    /// The first component: the remote an identifier would belong to.
    static func remoteComponent(of identifier: String) -> String {
        String(identifier.split(separator: "/").first ?? "")
    }

    /// A remote-relative path split into its folder and leaf (`a/b/c` → `a/b`, `c`).
    static func parentAndLeaf(of path: String) -> (parent: String, leaf: String) {
        let components = path.split(separator: "/").map(String.init)
        let parent = components.count > 1 ? components.dropLast().joined(separator: "/") : ""
        return (parent, components.last ?? path)
    }

    /// An item not in the cache is answered at once with a guess (waiting on the
    /// network deadlocks Terminal's `ls`): a name with an extension is a file.
    static func syntheticIsDirectory(leaf: String) -> Bool {
        !leaf.contains(".")
    }

    /// Where a rename within the same folder lands: `a/b/old` + `new` → `a/b/new`.
    static func renameTarget(path: String, newName: String) -> String {
        var parts = path.split(separator: "/")
        if !parts.isEmpty { parts.removeLast() }
        let folder = parts.joined(separator: "/")
        return folder.isEmpty ? newName : "\(folder)/\(newName)"
    }

    /// Where a move lands: the destination folder's path (as `String.path`
    /// gives it, `/` for a remote's root) plus the leaf name.
    static func moveTarget(destinationFolderPath: String, name: String) -> String {
        var folder = destinationFolderPath
        if folder.hasPrefix("/") { folder.removeFirst() }
        return folder.isEmpty ? name : "\(folder)/\(name)"
    }

    // MARK: - Remote gating

    /// Why an item's remote may not be reached through the File Provider.
    enum BlockedRemote: String, Equatable {
        /// Filen, or a remote wrapping it: not supported in the extension.
        case unsupported
        /// In lockdown and not unlocked right now.
        case locked
        /// Hidden from the Finder/Files by the user.
        case hidden
        /// Not (or no longer) enabled for the File Provider.
        case disabled
    }

    /// Nil when the item's remote may be used. Unsupported wins over locked,
    /// locked over hidden, hidden over disabled (that is the reason logged).
    static func blockedRemote(isEnabled: Bool, isHidden: Bool, isUnsupported: Bool,
                              isLocked: Bool = false) -> BlockedRemote? {
        if isUnsupported { return .unsupported }
        if isLocked { return .locked }
        if isHidden { return .hidden }
        if !isEnabled { return .disabled }
        return nil
    }

    /// The remotes shown at the root (and in the working set): enabled, not
    /// hidden, supported — in the enabled list's order.
    static func visibleRootRemotes(enabled: [String], hidden: Set<String>, isUnsupported: (String) -> Bool) -> [String] {
        enabled.filter { !hidden.contains($0) && !isUnsupported($0) }
    }

    /// Which enabled names belong to remotes the user deleted. A name goes only when
    /// a tombstone says it was deleted AND the config no longer has it: a name that is
    /// merely absent may be a partial config answer, and dropping those is what used
    /// to switch off remotes that still existed.
    static func deletedEnabledRemotes(enabled: [String], configured: Set<String>, deleted: Set<String>) -> [String] {
        enabled.filter { deleted.contains($0) && !configured.contains($0) }
    }

    /// The root items to report as deleted. A name that is enabled again was added
    /// back under the same name, so its folder is live.
    static func rootItemsToDelete(removed: [String], enabled: [String]) -> [String] {
        let live = Set(enabled)
        return removed.filter { !live.contains($0) }
    }

    // MARK: - Write routing overlay

    /// The identifier of a direct child of the write-routing destination.
    static func routedChildIdentifier(remote: String, destinationPath: String, name: String) -> String {
        let prefix = destinationPath.isEmpty ? remote : "\(remote)/\(destinationPath)"
        return "\(prefix)/\(name)"
    }

    /// A child of the routing destination is shown at the root unless it is
    /// empty, internal, or would shadow a remote (remote names always win).
    static func showsRoutedChild(name: String, remoteNames: Set<String>) -> Bool {
        !name.isEmpty && !isInternalFile(name) && !remoteNames.contains(name)
    }

    // MARK: - createItem routing

    /// The container a create targets.
    enum CreateParent: Equatable {
        case root
        /// The working set or the trash: the item lands without a prefix.
        case systemContainer
        case folder(String)
    }

    /// What a create does before anything is uploaded.
    enum CreateTarget: Equatable {
        /// A system file (.DS_Store …) or lock marker: acknowledge, never upload.
        case ignore(identifier: String)
        /// A folder at the root named after an enabled remote: it already exists.
        case existingRemote(String)
        /// A folder at the root that is not an enabled remote, with no write
        /// routing: evict the stale remote folder and acknowledge.
        case evictRootFolder(String)
        /// A file or folder at the root with no write routing: refuse with a
        /// message telling the user to configure a default write location.
        case refuseAtRoot
        /// Create at this identifier (`<remote>/<path>`), leaf NFC-normalized.
        case create(identifier: String)
    }

    static func createTarget(parent: CreateParent, filename: String, isFolder: Bool, enabledRemotes: Set<String>, nameIsUnsupportedRemote: Bool, routingDestination: String?) -> CreateTarget {
        let folderPrefix: String
        if case .folder(let identifier) = parent { folderPrefix = identifier + "/" } else { folderPrefix = "" }
        if isIgnoredForUpload(filename) {
            return .ignore(identifier: folderPrefix + filename)
        }
        let isRemoteName = enabledRemotes.contains(filename)
        var prefix = folderPrefix
        if parent == .root {
            if isFolder {
                if isRemoteName && !nameIsUnsupportedRemote { return .existingRemote(filename) }
                if routingDestination == nil { return .evictRootFolder(filename) }
            }
            if !isRemoteName {
                guard let destination = routingDestination else { return .refuseAtRoot }
                prefix = destination + "/"
            }
        }
        // mkdir and upload write the leaf precomposed (NFC), so the item is named that way too.
        return .create(identifier: prefix + filename.precomposedStringWithCanonicalMapping)
    }

    // MARK: - modifyItem

    /// The one operation a modifyItem call performs, chosen in this order.
    enum ModifyOperation: Equatable {
        /// Same folder, new name (a rename that also moves goes through `.move`).
        case rename
        /// New contents for a package document (a folder on disk).
        case uploadPackage
        /// New contents for a file.
        case uploadContents
        /// New parent (possibly on another remote), and maybe a new name.
        case move
        /// Dates, tags, last-used…: nothing for the service.
        case metadataOnly
    }

    static func modifyOperation(filenameChanged: Bool, parentChanged: Bool, hasContents: Bool, contentsIsDirectory: Bool) -> ModifyOperation {
        if filenameChanged && !parentChanged { return .rename }
        if hasContents { return contentsIsDirectory ? .uploadPackage : .uploadContents }
        if parentChanged { return .move }
        return .metadataOnly
    }

    /// The version modifyItem may echo: `baseVersion` carries our own modTime
    /// bytes, except the system's placeholder before a first sync (and a
    /// template's empty version), which must not be used as a modTime.
    static func knownModTime(baseVersion: Data, cachedModTime: String?) -> String? {
        FileProviderVersioning.modTime(fromVersion: baseVersion) ?? cachedModTime
    }

    /// The date to report for uploaded contents: when the system said the
    /// date changed, the date it gave us; otherwise the staged file's own.
    static func uploadedContentsDate(dateFieldChanged: Bool, remembered: Date?, staged: Date?) -> Date? {
        dateFieldChanged ? (remembered ?? staged) : (staged ?? remembered)
    }

    /// Services round modification times (pCloud: whole seconds), so two saves
    /// in one second get the same version and the system re-downloads over the
    /// open document. When the staged file is not at least a second newer than
    /// the version we have, it is uploaded stamped at base + 1 s.
    static func stampedUploadDate(staged: Date?, base: Date?) -> Date? {
        guard let base, let staged, staged < base.addingTimeInterval(1) else { return nil }
        return base.addingTimeInterval(1)
    }

    /// For a create that may already exist: true when the local file is
    /// clearly a newer edit (more than 2 s newer AND a different size), so it
    /// is uploaded; otherwise the service's copy is kept.
    static func localFileIsNewerEdit(localDate: Date?, localSize: Int64?, serverModTime: String, serverSize: Int64) -> Bool {
        guard let localDate, let serverDate = serverModTime.parseRcloneModTime() else { return false }
        return localDate > serverDate.addingTimeInterval(2) && (localSize ?? -1) != serverSize
    }

    /// A rename/move that failed with "not found" may already have happened
    /// (a retry after the first attempt went through): check the destination.
    static func isSourceNotFound(_ description: String) -> Bool {
        description.lowercased().contains("not found")
    }

    // MARK: - Item metadata

    /// The date shown for a server modTime: nil when it can't be parsed, and
    /// for Go's zero time or anything before 1970 (shown as year 0001 otherwise).
    static func displayDate(modTime: String) -> Date? {
        guard let date = modTime.parseRcloneModTime() else { return nil }
        return date > Date(timeIntervalSince1970: 0) ? date : nil
    }

    /// The content type for an item. A package stored as a folder must report a
    /// package type, or the system records a plain document and refuses to
    /// materialize a folder into it ("Is a directory").
    static func contentType(name: String, isDirectory: Bool, isRoot: Bool) -> UTType {
        let ext = (name as NSString).pathExtension.lowercased()
        if isDirectory, packageExtensions.contains(ext), let type = UTType(filenameExtension: ext, conformingTo: .package) {
            return type
        }
        if isDirectory || isRoot { return .folder }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        return .plainText
    }

    /// Images, video and audio (the media actions' activation rule).
    static func isMedia(_ type: UTType, isDirectory: Bool) -> Bool {
        !isDirectory && (type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio) || type.conforms(to: .audiovisualContent))
    }

    /// Everything else that isn't a folder or a PDF opens in the code editor.
    static func isCodeFile(_ type: UTType, isDirectory: Bool) -> Bool {
        !isDirectory && !isMedia(type, isDirectory: isDirectory) && !type.conforms(to: .pdf)
    }

    /// What an item may do. Packages are files to the system.
    enum CapabilityClass: Equatable {
        case root(acceptsNewItems: Bool)
        /// A remote's own folder: things go in and out of it, but it can't
        /// itself be renamed, moved or deleted (see `isRemoteRoot`).
        case remoteFolder
        case folder
        case file
    }

    static func capabilityClass(isRoot: Bool, isDirectory: Bool, identifier: String, writeRoutingConfigured: Bool) -> CapabilityClass {
        if isRoot { return .root(acceptsNewItems: writeRoutingConfigured) }
        let name = displayName(of: identifier)
        guard isDirectory && !isPackageName(name) else { return .file }
        return isRemoteRoot(identifier) ? .remoteFolder : .folder
    }

    /// A remote's own top-level folder: its identifier is the bare remote name
    /// (path "/" inside the remote). The service has no operation that renames,
    /// moves or deletes a remote; a delete of its path purges EVERYTHING in the
    /// remote, and a rename/move of it moves all of its contents. The system's
    /// own containers are handled before this is asked.
    static func isRemoteRoot(_ identifier: String) -> Bool {
        !identifier.isEmpty && !identifier.contains("/")
    }

    // MARK: - Packages

    /// One entry of a folder listing (what RemoteFiles reports).
    struct ListedEntry: Equatable {
        var name: String
        var path: String
        var isDir: Bool
        var modTime: String
    }

    /// A package's version: the newest modTime among the files directly inside
    /// it. Services don't move a folder's own modTime when a file inside
    /// changes, so the folder's date can't tell one save from the next; the
    /// files' dates can. Nil when the listing is the single-file form of the
    /// document (listing a file returns the file itself) or holds no dated file.
    static func packageVersion(path: String, listing: [ListedEntry]) -> String? {
        let leaf = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).precomposedStringWithCanonicalMapping
        let isSingleFile = listing.contains { entry in
            !entry.isDir && (entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).precomposedStringWithCanonicalMapping == trimmed
                             || (entry.name.precomposedStringWithCanonicalMapping == leaf && listing.count == 1))
        }
        if isSingleFile { return nil }
        return listing.filter { !$0.isDir }
            .compactMap { entry in entry.modTime.parseRcloneModTime().map { (entry.modTime, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    /// What to delete on the service after uploading a package: every entry
    /// the local package no longer has, except entries inside a stale folder
    /// (deleting the folder takes them with it). Disk names may be decomposed
    /// and the service's precomposed, so names are compared in one form.
    static func stalePackageEntries(localRelativePaths: [String], remote: [(relative: String, isDir: Bool)]) -> [String] {
        let keep = Set(localRelativePaths.map(\.precomposedStringWithCanonicalMapping))
        let stale = remote.filter { !keep.contains($0.relative.precomposedStringWithCanonicalMapping) }
        let staleDirs = stale.filter(\.isDir).map(\.relative)
        return stale.map(\.relative).filter { relative in !staleDirs.contains { relative.hasPrefix($0 + "/") } }
    }

    // MARK: - Downloads

    enum DownloadStrategy: Equatable {
        case imageOptimized, streaming, chunked, direct
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff"]

    /// Images by extension; others by whole megabytes (> 50 streaming, > 1 chunked).
    static func downloadStrategy(fileExtension: String, size: Int64) -> DownloadStrategy {
        if imageExtensions.contains(fileExtension.lowercased()) { return .imageOptimized }
        let megabytes = size / (1024 * 1024)
        if megabytes > 50 { return .streaming }
        if megabytes > 1 { return .chunked }
        return .direct
    }

    // MARK: - Enumeration paging

    /// Continuation pages the extension mints: `espg:<offset>`.
    static let pageTokenPrefix = "espg:"

    static func pageToken(offset: Int) -> Data {
        Data("\(pageTokenPrefix)\(offset)".utf8)
    }

    /// The offset a page points at. The system's sentinel pages (and anything
    /// we didn't mint) start from the top.
    static func pageOffset(_ page: Data) -> Int {
        guard let string = String(data: page, encoding: .utf8), string.hasPrefix(pageTokenPrefix),
              let offset = Int(string.dropFirst(pageTokenPrefix.count)) else { return 0 }
        return max(0, offset)
    }

    /// Walks one page of a folder listing: skips the entries earlier pages
    /// delivered, emits up to `pageSize`, and notices when more remain (the
    /// observer aborts the extension past its own item ceiling). Entries that
    /// are never shown are filtered before they are counted, so the offsets of
    /// every page refer to the same sequence.
    struct PageCursor {
        enum Step: Equatable {
            /// Not shown on this page (delivered earlier, or never shown).
            case skip
            /// Show it.
            case emit
            /// The page is full; stop and hand the system a continuation page.
            case pageFull
        }

        let startOffset: Int
        let pageSize: Int
        private(set) var skipped = 0
        private(set) var emitted = 0
        private(set) var moreComing = false

        init(startOffset: Int, pageSize: Int) {
            self.startOffset = max(0, startOffset)
            self.pageSize = pageSize
        }

        mutating func step(name: String) -> Step {
            // Never-shown entries are dropped BEFORE the cursor counts them: an
            // empty name counted as "skipped" on a later page but not as
            // "emitted" on the page that met it, so each one re-delivered an
            // item from the previous page.
            if name.isEmpty || isInternalFile(name) { return .skip }
            if skipped < startOffset {
                skipped += 1
                return .skip
            }
            if emitted >= pageSize {
                moreComing = true
                return .pageFull
            }
            emitted += 1
            return .emit
        }

        /// The offset the next page starts at, or nil when this page ended the listing.
        var nextOffset: Int? { moreComing ? startOffset + emitted : nil }
    }

    // MARK: - Sync anchors

    /// Changes with every build, so a new build re-lists what an old one listed.
    static func stableAnchor(build: String?) -> String {
        "stable-" + (build ?? "0")
    }

    /// The root's anchor: a djb2 hash of the enabled remotes (order-independent)
    /// and the write-routing settings, so toggling either re-enumerates the root.
    static func remotesAnchor(enabledRemotes: [String], routingEnabled: Bool, routingRemote: String, routingPath: String, stableAnchor: String) -> String {
        let input = "\(enabledRemotes.sorted().joined(separator: ","))|\(routingEnabled ? "1" : "0")|\(routingRemote)|\(routingPath)|\(stableAnchor)"
        var hash: UInt64 = 5381
        for byte in input.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return "ws-\(hash)"
    }

    /// `<remotes anchor>#<generation>`: a new generation means items to report.
    static func workingSetAnchor(remotesAnchor: String, generation: Int) -> String {
        "\(remotesAnchor)#\(generation)"
    }

    /// A working-set anchor stays usable while its remotes part is current; a
    /// remotes change expires it (full re-enumeration).
    static func workingSetAnchorIsCurrent(_ anchor: Data, remotesAnchor: String) -> Bool {
        let old = String(data: anchor, encoding: .utf8) ?? ""
        return old.split(separator: "#").first.map(String.init) == remotesAnchor
    }

    // MARK: - Errors

    /// NSFileProviderErrorDomain and the codes classified here (FileProvider is
    /// not linked into every target that compiles this file; a test pins them).
    static let fileProviderErrorDomain = "NSFileProviderErrorDomain"
    static let notAuthenticatedCode = -1000
    static let insufficientQuotaCode = -1003
    static let serverUnreachableCode = -1004

    /// Why a listing failed, for the app to explain after the system's "Sign in".
    enum ListingFailureReason: String, Equatable {
        case encryptedRemoteKeyNotCached = "encrypted_remote"
        case largeDirectoryMemoryLimit = "large_directory"
        case unknown
    }

    static func listingFailureReason(_ errorText: String) -> ListingFailureReason {
        if errorText.contains("SCRYPT_CACHE_MISS") || errorText.contains("Encryption key not cached")
            || errorText.contains("scrypt") || errorText.contains("crypt") || errorText.contains("cipher") {
            return .encryptedRemoteKeyNotCached
        }
        if errorText.contains("memory") || errorText.contains("EXC_RESOURCE") || errorText.contains("Jetsam") {
            return .largeDirectoryMemoryLimit
        }
        return .unknown
    }

    /// Only a real auth problem may be reported as notAuthenticated: it pauses
    /// the whole domain until something clears it. Everything else is transient.
    static func isAuthFailure(_ errorText: String) -> Bool {
        let lowered = errorText.lowercased()
        return ["auth", "credential", "401", "403", "access denied", "token"].contains { lowered.contains($0) }
    }

    /// Worth one quick retry of a listing.
    static func isRetryableListingError(domain: String, code: Int, description: String) -> Bool {
        if domain == fileProviderErrorDomain, [serverUnreachableCode, insufficientQuotaCode, notAuthenticatedCode].contains(code) {
            return true
        }
        if domain == NSURLErrorDomain, [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
                                        NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorNetworkConnectionLost].contains(code) {
            return true
        }
        let lowered = description.lowercased()
        return ["network", "connection", "server", "unreachable", "timeout"].contains { lowered.contains($0) }
    }

    // MARK: - Serving from the Keep Offline mirrors

    /// The remote could not be REACHED (as opposed to answering "no"): the one
    /// case where a listing or a download is served from the Keep Offline
    /// mirrors instead. A remote that answers "not found", "forbidden" or "sign
    /// in again" is telling the truth about the file, and a stale mirror must
    /// not contradict it.
    ///
    /// Network wording is checked BEFORE auth wording: an OAuth remote that is
    /// offline fails refreshing its token ("couldn't fetch token: Post
    /// https://oauth2…: dial tcp: lookup …: no such host"), which reads as an
    /// auth failure to `isAuthFailure` and is nothing of the kind.
    static func isRemoteUnreachable(domain: String, code: Int, errorText: String) -> Bool {
        let lowered = errorText.lowercased()
        let networkWords = ["no such host", "dial tcp", "dial udp", "i/o timeout", "connection refused", "connection reset",
                            "network is unreachable", "network is down", "no route to host", "host is down",
                            "not connected to the internet", "internet connection appears to be offline",
                            "context deadline exceeded", "tls handshake timeout", "timed out", "temporary failure in name resolution",
                            "could not connect to the server", "cannot connect to host", "network connection was lost",
                            "server misbehaving", "broken pipe", "unexpected eof"]
        if networkWords.contains(where: { lowered.contains($0) }) { return true }
        if ["not found", "404", "no such file", "doesn't exist", "does not exist"].contains(where: { lowered.contains($0) }) { return false }
        if isAuthFailure(errorText) || listingFailureReason(errorText) == .encryptedRemoteKeyNotCached { return false }
        if domain == NSURLErrorDomain {
            return [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                    NSURLErrorDNSLookupFailed, NSURLErrorNetworkConnectionLost, NSURLErrorInternationalRoamingOff,
                    NSURLErrorDataNotAllowed, NSURLErrorSecureConnectionFailed].contains(code)
        }
        // The extension's own verdict, where the listing went through the
        // app's local server and only the verdict survives.
        if domain == fileProviderErrorDomain { return code == serverUnreachableCode }
        if domain == NSPOSIXErrorDomain {
            return [Int(ENETDOWN), Int(ENETUNREACH), Int(EHOSTDOWN), Int(EHOSTUNREACH), Int(ETIMEDOUT),
                    Int(ECONNREFUSED), Int(ECONNRESET), Int(ENOTCONN)].contains(code)
        }
        return false
    }

    /// userInfo key under which a listing failure carries what rclone said.
    static let rcloneErrorTextKey = "ESRcloneErrorText"

    /// Every string an error carries, for classifying it: the localized
    /// description alone often leaves out the underlying rclone text.
    static func errorText(_ error: Error) -> String {
        let ns = error as NSError
        let description = ns.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
        let underlying = (ns.userInfo[NSUnderlyingErrorKey] as? Error).map { String(describing: $0) } ?? ""
        return "\(error.localizedDescription) \(String(describing: error)) \(description) \(underlying)"
    }

    static func isRemoteUnreachable(_ error: Error) -> Bool {
        let ns = error as NSError
        // What rclone said decides, when the error carries it: the error's own
        // domain and text are a generic "no such item" in that case.
        if let said = ns.userInfo[rcloneErrorTextKey] as? String {
            return isRemoteUnreachable(domain: "rclone", code: 0, errorText: said)
        }
        // An error that wraps another is judged by what it wraps: a failed
        // upload is reported to the system as "not connected" whatever went
        // wrong (so that it is retried), and only the cause says whether the
        // remote was unreachable.
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isRemoteUnreachable(underlying)
        }
        return isRemoteUnreachable(domain: ns.domain, code: ns.code, errorText: errorText(error))
    }

    /// See FileProviderExtension.lastKnownItem. An upload is newer knowledge
    /// than a listing (uploads do not rewrite the stored listing); the listing
    /// still supplies the size when it describes that same version.
    static func lastKnownItem(uploadedVersion: String?, listed: FolderChangeLogic.Entry?, isPackage: Bool)
        -> (isDir: Bool, modTime: String, size: Int64)? {
        if let uploadedVersion, !uploadedVersion.isEmpty {
            if let listed, listed.modTime == uploadedVersion { return (listed.isDir, listed.modTime, listed.size) }
            return (isPackage, uploadedVersion, -1)
        }
        if let listed { return (listed.isDir, listed.modTime, listed.size) }
        return nil
    }

    /// What the extension remembers, briefly, about remotes that did not answer.
    ///
    /// An unreachable remote takes rclone minutes to give up on (retries), and
    /// the system only runs a few of the extension's operations at a time: a
    /// handful of listings stuck on a dead remote hold up everything behind
    /// them, including the folders the Keep Offline mirrors could answer at
    /// once. So for a short window after a remote FAILED as unreachable, every
    /// listing and download for it is answered without asking it again (from a
    /// mirror, or with the same retryable error). After a remote was merely
    /// SLOW (the grace period ran out) only mirrored content skips it. The
    /// window is short so a remote that comes back is noticed quickly; any
    /// answer from the remote ends it.
    struct ReachabilityMemory {
        static let window: TimeInterval = 30

        /// A remote that answered this recently is taken to be reachable: an
        /// operation on it need not ask first what the service holds.
        static let freshness: TimeInterval = 10

        private(set) var unreachableUntil: [String: Date] = [:]
        private(set) var slowUntil: [String: Date] = [:]
        private(set) var answeredAt: [String: Date] = [:]

        mutating func noteUnreachable(_ remote: String, now: Date) {
            unreachableUntil[remote] = now.addingTimeInterval(Self.window)
            answeredAt[remote] = nil
        }

        mutating func noteSlow(_ remote: String, now: Date) {
            slowUntil[remote] = now.addingTimeInterval(Self.window)
        }

        mutating func noteReachable(_ remote: String, now: Date = Date()) {
            unreachableUntil[remote] = nil
            slowUntil[remote] = nil
            answeredAt[remote] = now
        }

        /// The remote answered within the last few seconds.
        func answeredRecently(_ remote: String, now: Date) -> Bool {
            answeredAt[remote].map { now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) < Self.freshness } ?? false
        }

        /// The remote failed as unreachable moments ago: don't ask it again yet.
        func isUnreachable(_ remote: String, now: Date) -> Bool {
            unreachableUntil[remote].map { now < $0 } ?? false
        }

        /// Unreachable or slow moments ago: mirrored content should not wait for it.
        func isSuspect(_ remote: String, now: Date) -> Bool {
            isUnreachable(remote, now: now) || (slowUntil[remote].map { now < $0 } ?? false)
        }
    }

    /// What to hand the system for a folder whose remote is unreachable, or nil
    /// to fail the listing as before (the system then keeps what it has).
    ///
    /// - `mirror`: the folder's children according to the Keep Offline mirrors.
    /// - `snapshot`: the last complete listing handed to the system, if kept.
    /// - `systemMayHoldListing`: false only when the system is KNOWN never to
    ///   have been given a listing of this folder.
    ///
    /// With a snapshot the answer is the snapshot plus anything only the mirror
    /// has: complete, so nothing the system holds disappears, and every item
    /// keeps the version it was last listed with. Without one, the mirror alone
    /// is a PARTIAL listing and is only safe for a folder the system has never
    /// listed; for any other folder the answer is nil.
    static func offlineFolderListing(mirror: [String: FolderChangeLogic.Entry],
                                     snapshot: [String: FolderChangeLogic.Entry]?,
                                     systemMayHoldListing: Bool) -> [String: FolderChangeLogic.Entry]? {
        guard !mirror.isEmpty else { return nil }
        if let snapshot {
            return snapshot.merging(mirror) { listed, _ in listed }
        }
        return systemMayHoldListing ? nil : mirror
    }

    // MARK: - Custom actions

    static let refreshActionID = "com.blainemiller.respace.remote.action.Refresh"

    /// Actions handed to the app through its URL scheme (macOS). Time Portal
    /// and Public Link are handled by the extension UI on iOS.
    static let actionHosts: [String: String] = [
        "com.blainemiller.respace.remote.action.OpenInCodeEditor": "code-editor",
        "com.blainemiller.respace.remote.action.RequestFiles": "request-files",
        "com.blainemiller.respace.remote.action.OpenInMediaGallery": "media-gallery",
        "com.blainemiller.respace.remote.action.TimePortal": "timeportal",
        "com.blainemiller.respace.remote.action.PublicLink": "public-link",
    ]

    /// `enterspace://<host>?path=<identifier>` for an app-handled action.
    static func actionURL(actionID: String, identifier: String) -> URL? {
        guard let host = actionHosts[actionID] else { return nil }
        var components = URLComponents()
        components.scheme = "enterspace"
        components.host = host
        components.queryItems = [URLQueryItem(name: "path", value: identifier)]
        return components.url
    }

    /// Whether a Refresh re-lists the item itself (true: it is a folder — a
    /// remote, a tracked folder, a cached folder, or something that doesn't
    /// stat as a file) or the folder holding it (false: a file). `statsAsFile`
    /// costs a network call, so it is asked last and only when nothing is known.
    static func refreshRelistsItself(identifier: String, isTracked: Bool, cachedIsDirectory: Bool?, statsAsFile: () -> Bool) -> Bool {
        if !identifier.contains("/") || isTracked { return true }
        if let cachedIsDirectory { return cachedIsDirectory }
        return !statsAsFile()
    }

    // MARK: - Item cache

    /// What enumeration learned about items, so item(for:) answers without the
    /// network (many concurrent lookups from `ls` deadlocked the VFS).
    struct ItemCache {
        struct Entry: Equatable {
            var isDir: Bool
            var modTime: String
            var size: Int64
        }

        static let expiry: TimeInterval = 300
        static let pruneThreshold = 2000
        /// The version reported for a remote nothing has been listed in yet.
        static let fallbackModTime = "2024-01-01T00:00:00Z"

        private var entries: [String: (entry: Entry, at: TimeInterval)] = [:]

        var count: Int { entries.count }

        mutating func put(_ identifier: String, _ entry: Entry, now: TimeInterval) {
            entries[identifier] = (entry, now)
            if entries.count > Self.pruneThreshold {
                entries = entries.filter { now - $0.value.at < Self.expiry }
            }
        }

        /// The cached entry while fresh; an expired one is dropped.
        mutating func get(_ identifier: String, now: TimeInterval) -> Entry? {
            guard let cached = entries[identifier] else { return nil }
            if now - cached.at > Self.expiry {
                entries[identifier] = nil
                return nil
            }
            return cached.entry
        }

        /// The newest fresh modTime under `<remote>/` (the remote folder's version).
        func latestModTime(remote: String, now: TimeInterval) -> String {
            let prefix = "\(remote)/"
            return entries
                .filter { $0.key.hasPrefix(prefix) && now - $0.value.at < Self.expiry }
                .map(\.value.entry.modTime)
                .max() ?? Self.fallbackModTime
        }
    }

    // MARK: - Rename redirects

    /// Recently renamed/moved identifiers, so a lookup of the old identifier
    /// (or anything under it) is recognised as gone. Small and short-lived:
    /// the extension's memory budget is tiny.
    struct RenameRedirects {
        static let capacity = 8
        static let expiry: TimeInterval = 30

        private var entries: [(old: String, new: String, at: TimeInterval)] = []

        var count: Int { entries.count }

        mutating func track(from old: String, to new: String, now: TimeInterval) {
            entries.removeAll { $0.old == old }
            entries.append((old, new, now))
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        }

        /// The new identifier for `old`: an exact match first, then a child of
        /// a renamed folder (`old/x` → `new/x`).
        func newIdentifier(for old: String, now: TimeInterval) -> String? {
            let fresh = entries.filter { now - $0.at < Self.expiry }
            if let exact = fresh.first(where: { $0.old == old }) { return exact.new }
            for entry in fresh where old.hasPrefix(entry.old + "/") {
                return entry.new + old.dropFirst(entry.old.count)
            }
            return nil
        }
    }

    // MARK: - Local dates

    /// The file's own modification date per identifier, echoed while the
    /// version is unchanged (fileproviderd writes the returned date to the
    /// file; a rounded server date reads as "changed by another application").
    struct LocalDates: Codable, Equatable {
        struct Entry: Codable, Equatable {
            let date: Double
            let version: String
        }

        static let capacity = 2000

        private(set) var entries: [String: Entry]

        init(entries: [String: Entry] = [:]) {
            self.entries = entries
        }

        /// Records `date` for `identifier` at `version`. Returns false when
        /// nothing changed (no write needed). Past capacity the book starts over.
        @discardableResult
        mutating func remember(_ date: Date?, for identifier: String, version: String) -> Bool {
            guard let date else { return false }
            let entry = Entry(date: date.timeIntervalSince1970, version: version)
            if entries[identifier] == entry { return false }
            if entries.count > Self.capacity { entries.removeAll() }
            entries[identifier] = entry
            return true
        }

        /// The remembered date, only while the item is still at `version`.
        func date(for identifier: String, version: String?) -> Date? {
            guard let version, let entry = entries[identifier], entry.version == version else { return nil }
            return Date(timeIntervalSince1970: entry.date)
        }

        // Persisted as the bare dictionary (fpe_local_dates.json predates this type).
        init(from decoder: Decoder) throws {
            entries = try decoder.singleValueContainer().decode([String: Entry].self)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(entries)
        }
    }
}
