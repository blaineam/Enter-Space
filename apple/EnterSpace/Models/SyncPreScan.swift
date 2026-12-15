//
//  SyncPreScan.swift
//  Enter Space
//
//  One-pass source-tree walk that produces:
//    1. Transient exclude patterns for things rclone shouldn't touch on this run
//       (mount points inside source, items flagged kCFURLIsExcludedFromBackupKey).
//    2. A list of symlink/alias targets that fall OUTSIDE the source root and aren't
//       under any other scheduled sync — these become secondary backup jobs so the
//       linked data is still recoverable.
//
//  Why we do this at sync time instead of leaving it to rclone:
//    - rclone does not understand the Apple per-file "exclude from backup" extended
//      attribute (`com.apple.metadata:com_apple_backup_excludeFile` / URLResourceKey
//      `isExcludedFromBackupKey`). Time Machine and Arq honour it; we should too.
//    - rclone's `--one-file-system` covers mount-boundary safety, but only at the
//      transfer step. We want to *also* explain in the logs which mounts we found
//      and skipped, so users understand why their backup is smaller than expected.
//    - Symlink target follow-once needs cross-sync coverage analysis, which rclone
//      can't do — only Enter Space knows what other scheduled syncs exist.
//
//  This walk is the same magnitude of work that rclone's own walk would do, so it
//  roughly doubles initial source-listing time on a cold filesystem cache. In
//  exchange you get correctness + observability.
//

import Foundation

// MARK: - Public types

struct SyncPreScanResult {
    /// Rclone filter patterns to merge into this run's `_filter` config.
    /// Already in rclone format (paths relative to the source root, leading separators stripped).
    /// Each entry will be passed as an exclude (`-` type).
    var transientExcludePatterns: [String] = []

    /// Symlink/alias paths inside the source tree whose targets fall OUTSIDE the
    /// source and aren't covered by any other scheduled sync.
    var externalSymlinkTargets: [ExternalSymlinkTarget] = []

    /// Mount points the walker bailed on. Reported for logging / UI.
    var detectedMountPoints: [URL] = []

    /// Items skipped due to the Apple "exclude from backup" attribute. Reported for logging.
    var excludeFromBackupHits: [URL] = []

    /// Items macOS REFUSED to let us read, as opposed to ones we chose to skip.
    ///
    /// Both kinds: directories the enumerator could not list, and individual
    /// FILES this sandboxed process cannot open. The second kind used to be
    /// invisible here and failed whole runs — see the readability probe in the
    /// walk.
    ///
    /// The walk has always continued past these (see the enumerator's `errorHandler`), which is
    /// right — one unreadable folder must not fail a whole backup. But it recorded nothing, so a
    /// declined permission prompt was indistinguishable from an empty folder: the subtree simply
    /// never appeared in the backup, and macOS remembers the refusal, so it stayed missing on every
    /// later run with nothing to explain why. A backup that silently omits a folder is the failure
    /// mode that matters most for this app — you don't find out until you need the file back.
    var permissionDeniedPaths: [URL] = []

    /// Files that were dataless iCloud placeholders (`.notDownloaded`) at scan time —
    /// i.e. the ones this run is about to materialize just by reading them. The
    /// post-sync eviction pass evicts exactly this set and nothing else, so files the
    /// user deliberately keeps downloaded stay downloaded. Only populated when
    /// `Options.recordDatalessICloudItems` is on.
    var datalessICloudItems: [URL] = []

    /// Sparse files skipped because copying them would move overwhelmingly more bytes than they
    /// contain — see `SparseFileGuard`. Excluded from the run AND reported, because the size a
    /// sparse file reports is the one thing a user cannot see for themselves: Finder, `ls` and the
    /// backup's own estimate all repeat the filesystem's claim. Naming the file with both numbers
    /// is the only way the skip is checkable.
    var sparseFileHits: [SparseFileGuard.Hit] = []

    /// Total entries visited. Useful for "scanned N files in T seconds" telemetry.
    var entriesVisited: Int = 0

    /// Directories pruned because the sync's own exclude filters cover their whole
    /// subtree (rclone would never list them). Reported for logging.
    var directoriesPrunedByFilter: Int = 0

    /// True if the walk was aborted early via Options.shouldCancel. The result is
    /// partial; callers should treat the run as cancelled, not completed.
    var wasAborted: Bool = false
}

struct ExternalSymlinkTarget: Hashable {
    /// The link's absolute path inside the source (e.g. `/Users/x/Projects/foo` -> alias).
    var linkPath: String
    /// The resolved absolute target path (e.g. `/Volumes/External/Foo`).
    var targetPath: String
    /// Whether the resolved target is a directory.
    var targetIsDirectory: Bool
}

// MARK: - Pre-scan

enum SyncPreScan {

    /// Escaping-closure-safe accumulator for the enumerator's `errorHandler` (which cannot capture
    /// a mutating local).
    private final class DeniedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        func add(_ url: URL) {
            lock.lock(); defer { lock.unlock() }
            // One entry per refused directory — a deep tree would otherwise report it repeatedly.
            if !urls.contains(url) { urls.append(url) }
        }
        var all: [URL] {
            lock.lock(); defer { lock.unlock() }
            return urls
        }
    }

    /// Is this the system refusing us, as opposed to a vanished file or an unplugged volume?
    ///
    /// The distinction matters because a refusal is actionable — the person can grant access — and
    /// the others are not. Reporting a disconnected drive as "permission denied" would send someone
    /// to Privacy settings to fix a cable.
    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            return ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError
        }
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(EPERM) || ns.code == Int(EACCES)
        }
        return false
    }

    /// Where the walk should actually start, given the security-scoped URL the
    /// bookmark resolved to and the source path the sync declares.
    ///
    /// These are NOT the same thing, and conflating them is expensive and unsafe.
    /// `sourceURL` in `performSync` is resolved purely from `sourceBookmarkData`,
    /// and the iCloud app-containers job deliberately carries the HOME bookmark
    /// because a bookmark scoped to `com~apple~CloudDocs` grants nothing on its
    /// siblings. Walking the bookmark's own root therefore enumerated the entire
    /// home folder for a job whose source is `~/Library/Mobile Documents` — 1.2M
    /// entries against a ~9k source. Slow was the least of it: the dataless
    /// eviction set would have been collected from all of `$HOME`, and the
    /// transient exclude patterns (which are relative paths) would have been
    /// computed against `$HOME` and then handed to a run rooted at Mobile
    /// Documents, silently excluding the wrong files.
    ///
    /// Only ever NARROWS. The declared path is honoured solely when it lies
    /// inside the granted scope, so a stale or wrong `sourcePath` can never point
    /// the walk somewhere the bookmark doesn't cover.
    static func scanRoot(grantedURL: URL, declaredSourcePath: String) -> URL {
        let granted = grantedURL.standardizedFileURL
        guard !declaredSourcePath.isEmpty else { return granted }
        let declared = URL(fileURLWithPath: declaredSourcePath).standardizedFileURL
        guard declared.path.hasPrefix(granted.path + "/") else { return granted }
        return declared
    }

    struct Options {
        /// Detect mounts inside the source and add transient excludes for them.
        /// Independent of `--one-file-system`; we add the exclude so the run's logs
        /// list exactly what was skipped, and so rclone's own listing is shorter.
        var detectMountBoundaries: Bool
        /// Honor `URLResourceKey.isExcludedFromBackupKey` (the kCFURL attribute).
        var honorExcludeFromBackupAttr: Bool
        /// Resolve symlinks and aliases; record targets that fall outside source.
        var collectExternalSymlinks: Bool
        /// Record files whose iCloud download status is `.notDownloaded` into
        /// `SyncPreScanResult.datalessICloudItems`.
        ///
        /// Backing up an offloaded iCloud tree materializes it: rclone reads every
        /// file, and the OS faults each one down as a side effect. A 200GB iCloud
        /// container therefore ends the run as 200GB of local disk, which is
        /// precisely what "Optimize Mac Storage" existed to prevent. Recording the
        /// pre-run state here is what lets the post-sync pass put it back — evicting
        /// what the backup pulled down WITHOUT touching files the user chose to keep
        /// local. Off by default: reading the status key costs a stat per entry, and
        /// eviction is destructive-adjacent enough to be opt-in.
        var recordDatalessICloudItems: Bool = false
        /// Existing scheduled syncs (used to decide whether a target is already covered).
        /// Only sources are inspected; destinations don't count as "covered" for backup purposes.
        var otherSyncSources: [String]

        /// The sync's own exclude filter patterns (rclone grammar). Directories whose
        /// whole subtree is excluded by one of these are PRUNED from the walk — rclone
        /// will never list them, so pre-scanning them is pure wasted work. Before this
        /// existed the home-backup pre-scan walked ~/Library/CloudStorage — i.e. the
        /// app's own File Provider mount of the DESTINATION remote — turning a local
        /// walk into hours of remote directory listings.
        var excludeFilters: [String] = []
        /// The sync's include filter patterns. A directory is only pruned if no include
        /// pattern could re-include something inside it (rclone rules are ordered, so an
        /// include may punch a hole in a broader exclude).
        var includeFilters: [String] = []
        /// Skip files that are mostly holes — a sparse disk image reports a size it does not
        /// occupy, and the holes read back as zeros, so copying one transfers its CLAIMED size.
        /// Docker Desktop's `Docker.raw` is the canonical case: 3.6 TiB claimed, 4.5 GiB real.
        ///
        /// On by default. Costs two extra prefetched attributes per entry on the walk, and one
        /// `lstat` for the rare file that clears the size thresholds. See `SparseFileGuard`.
        var skipSparseFiles: Bool = true

        /// Polled every few hundred entries; return true to abort the walk early.
        /// The partial result is still returned.
        var shouldCancel: (() -> Bool)? = nil
        /// Called periodically (every ~10k entries) with the running visit count so the
        /// caller can surface "still scanning" progress in the UI.
        var onProgress: ((Int) -> Void)? = nil

        static let homeBackup = Options(
            detectMountBoundaries: true,
            honorExcludeFromBackupAttr: true,
            collectExternalSymlinks: true,
            otherSyncSources: []
        )

        static let off = Options(
            detectMountBoundaries: false,
            honorExcludeFromBackupAttr: false,
            collectExternalSymlinks: false,
            otherSyncSources: []
        )
    }

    /// Walk `sourceURL` once and produce a pre-scan result. The caller is responsible
    /// for holding the appropriate security-scoped resource (typically the home folder
    /// bookmark) — this function does not call start/stopAccessingSecurityScopedResource.
    static func run(sourceURL: URL, options: Options) -> SyncPreScanResult {
        var result = SyncPreScanResult()

        // Normalize the source URL once. We compare paths as strings against
        // `source.path + "/"` so we don't accidentally treat a sibling `/Users/blaine2`
        // as outside `/Users/blaine`.
        let source = sourceURL.standardizedFileURL
        let sourcePath = source.path
        let sourcePrefix = sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/"

        // Source volume identifier — anything with a different volumeIdentifier is a
        // crossed mount boundary. macOS distinguishes APFS volumes, NFS/SMB mounts,
        // external disks, FUSE mounts, etc. all by this value.
        let sourceVolumeID = volumeIdentifier(of: source)

        // Prefetched URL resource keys. Reading these in bulk via the enumerator is
        // dramatically faster than per-file `getResourceValues` round trips.
        var prefetchKeys: [URLResourceKey] = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isAliasFileKey,
            .volumeIdentifierKey,
            .isExcludedFromBackupKey,
        ]
        // Only asked for when the caller wants the eviction set — it's one more
        // attribute per entry on every walk that would otherwise never read it.
        if options.recordDatalessICloudItems {
            prefetchKeys.append(.ubiquitousItemDownloadingStatusKey)
        }
        // Logical size and bytes-on-disk, for the sparse check. Prefetched in bulk with everything
        // else rather than stat'd per file: the guard has to look at every regular file to find the
        // one that matters, and a syscall per entry across a home folder is millions of syscalls.
        if options.skipSparseFiles {
            prefetchKeys.append(contentsOf: [.fileSizeKey, .fileAllocatedSizeKey, .isRegularFileKey])
        }

        // Crucial enumerator option:
        //   .skipsHiddenFiles is FALSE — we want to see dotfiles so we can pick up
        //                                 their exclude attribute and so the user's
        //                                 own dotfile excludes match.
        //   We resolve symlinks ourselves; don't follow them in the walk itself.
        let deniedPaths = DeniedPaths()

        guard let enumerator = FileManager.default.enumerator(
            at: source,
            includingPropertiesForKeys: prefetchKeys,
            options: [.producesRelativePathURLs],
            errorHandler: { url, error in
                // Permission errors are expected (we may not have full disk access for
                // some subpaths). Don't abort the whole walk — just log and continue.
                print("⚠️ SyncPreScan: skipping \(url.path): \(error.localizedDescription)")
                // Record the ones that are macOS saying "no", so the run can report a backup that
                // silently omitted a folder. A vanished file or an unplugged drive is not that.
                if Self.isPermissionError(error) { deniedPaths.add(url) }
                return true
            }
        ) else {
            print("❌ SyncPreScan: failed to create enumerator at \(sourcePath)")
            return result
        }

        // Pre-compile "covered by another sync" check: a target is considered covered
        // if its path is equal to OR a descendant of any other sync's source path.
        let otherCoverage = options.otherSyncSources.map { $0.hasSuffix("/") ? $0 : $0 + "/" }

        // Pre-compile the sync's own exclude filters into prune matchers. Anything
        // these cover is invisible to rclone, so walking it here is wasted work at
        // best — and catastrophically expensive when the excluded tree is a File
        // Provider mount (every directory listing becomes a network round-trip).
        let pruner = FilterPruner(
            excludePatterns: options.excludeFilters,
            includePatterns: options.includeFilters
        )

        let prefetchKeySet = Set(prefetchKeys)

        while let element = enumerator.nextObject() {
            guard let url = element as? URL else { continue }
            result.entriesVisited += 1

            if result.entriesVisited % 256 == 0, options.shouldCancel?() == true {
                result.wasAborted = true
                result.permissionDeniedPaths = deniedPaths.all
                print("⚠️ SyncPreScan: aborted by caller after \(result.entriesVisited) entries")
                return result
            }
            if result.entriesVisited % 10_000 == 0 {
                options.onProgress?(result.entriesVisited)
            }

            // PRUNE BEFORE STATTING — the stat is the thing that hangs.
            //
            // `isEnterSpaceFileProviderDomain` exists so this walk never enters
            // the app's OWN File Provider domain, and the comment below says the
            // point is "to never descend into (or stat around in) trees rclone
            // won't touch". But the check ran AFTER `resourceValues`, so every
            // entry in that domain was stat'd first to find out whether to skip
            // it — and a stat inside a File Provider domain is a SYNCHRONOUS
            // XPC round trip to the provider daemon, which is this same app.
            //
            // Field evidence (iOS 27.0, 6.3.7 build 1054, after 6h12m): two
            // threads parked in
            // `__NSXPCCONNECTION_IS_WAITING_FOR_A_SYNCHRONOUS_REPLY__` →
            // `FPXPCAutomaticErrorProxy`, a third in `attributesOfItem` →
            // `__getattrlist`, main thread idle, process SIGABRT'd. The same
            // hazard `FolderBookmark.resolveURL` was time-boxed for — this call
            // site just never got the treatment.
            //
            // The path test is pure string work, so doing it first costs
            // nothing and removes the round trip entirely.
            let earlyRelative = relativeRclonePath(of: url, under: source)
            if isEnterSpaceFileProviderDomain(earlyRelative) {
                result.directoriesPrunedByFilter += 1
                enumerator.skipDescendants()
                continue
            }

            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: prefetchKeySet)
            } catch {
                // If we can't even read attributes, treat as a soft error and continue.
                // Don't add it to filters — we'd risk excluding something that's actually fine.
                continue
            }

            // Compute the path relative to source root for rclone filter patterns.
            // FileManager with .producesRelativePathURLs sets url.relativePath when
            // enumerating from a base URL, but we still normalize defensively.
            let relativeForFilter = earlyRelative

            // ── Prune anything the sync's own filters exclude ──
            // Must run before every other check: the whole point is to never descend
            // into (or stat around in) trees rclone won't touch. This includes the
            // home template's Library/CloudStorage/** rule — the app's own File
            // Provider domain lives there, and enumerating it walks the destination
            // remote one network call per directory.
            let isDir = values.isDirectory ?? false
            if isDir {
                if pruner.shouldPruneDirectory(relativeForFilter)
                    || isEnterSpaceFileProviderDomain(relativeForFilter) {
                    result.directoriesPrunedByFilter += 1
                    enumerator.skipDescendants()
                    continue
                }
            } else if pruner.matchesExcludedFile(relativeForFilter) {
                continue
            }

            // ── Mount boundary check ──
            // Compare volumeIdentifierKey; if different from source's, this entry sits
            // on a different filesystem. We add an exclude rule and stop descending.
            if options.detectMountBoundaries,
               let entryVol = values.volumeIdentifier,
               let srcVol = sourceVolumeID,
               !areVolumesEqual(entryVol, srcVol) {
                result.detectedMountPoints.append(url)
                if let pattern = excludePattern(for: relativeForFilter, isDirectory: true) {
                    result.transientExcludePatterns.append(pattern)
                }
                enumerator.skipDescendants()
                continue
            }

            // ── kCFURLIsExcludedFromBackupKey check ──
            // Apple's per-file "do not back this up" flag. Apps set it on caches,
            // throwaway dirs, derived data, etc. Honoring it gives us a curated
            // exclude list maintained by every app developer on macOS.
            if options.honorExcludeFromBackupAttr,
               values.isExcludedFromBackup == true {
                result.excludeFromBackupHits.append(url)
                let isDir = values.isDirectory ?? false
                if let pattern = excludePattern(for: relativeForFilter, isDirectory: isDir) {
                    result.transientExcludePatterns.append(pattern)
                }
                if isDir {
                    enumerator.skipDescendants()
                }
                continue
            }

            // ── Sparse file check ──
            // A sparse file reports a size it does not occupy. The holes read back as zeros, so
            // copying one transfers the REPORTED size — Docker Desktop's `Docker.raw` claimed
            // 3.6 TiB while holding 4.5 GiB. Nothing downstream can catch this: rclone asks the
            // filesystem how big the file is and gets the same answer we would.
            //
            // Placed after the filter and attribute checks so a file already excluded by name (see
            // `DefaultSyncExcludes.virtualMachineDisks`) never reaches it and never gets reported
            // twice, and before the iCloud branch so a skipped file is not recorded for eviction.
            //
            // Two phases. The prefetched sizes decide almost everything for free; only a file that
            // clears both size floors and the ratio pays for `SparseFileGuard.measure`, which
            // costs one `lstat` and is what rules out APFS compression — a well-compressed archive
            // also allocates less than its logical size, and skipping one would be real data loss.
            // ── Unreadable to US, specifically ──
            //
            // A file this process cannot OPEN will fail the whole run: rclone
            // attempts it, gets EPERM, and one error fails a backup that copied
            // everything else. Reported from the field: a 41-minute, 2.77 GB
            // "Home" run failed on a single 80-byte file,
            // `Library/Preferences/ByHost/com.apple.MobileSMS.<uuid>.plist`.
            //
            // WHY THE EXISTING DETECTION MISSED IT. `permissionDeniedPaths` is
            // fed only by the enumerator's `errorHandler`, which fires when a
            // DIRECTORY cannot be listed. `ByHost/` lists fine and that plist
            // stats fine — only `open(2)` is refused — so nothing recorded it.
            //
            // And this is the SANDBOX, not a TCC prompt the user can grant:
            // the same file reads fine from a shell with Full Disk Access and
            // not from inside this app. No amount of user consent fixes it, so
            // there is nothing to ask for and nothing to retry.
            //
            // `isReadableFile` is `access(R_OK)` — one cheap syscall on a walk
            // that is already doing `resourceValues` per entry. Regular files
            // only: directories are covered by the errorHandler above, and
            // probing sockets/fifos would be meaningless.
            //
            // These are EXCLUDED and RECORDED, never silently dropped. A backup
            // that omits a file without saying so is the failure this app cares
            // most about, and `permissionDeniedPaths` is already surfaced.
            if !isDir,
               values.isRegularFile == true,
               !FileManager.default.isReadableFile(atPath: url.path) {
                deniedPaths.add(url)
                if let pattern = excludePattern(for: relativeForFilter, isDirectory: false) {
                    result.transientExcludePatterns.append(pattern)
                }
                continue
            }

            if options.skipSparseFiles,
               !isDir,
               values.isRegularFile == true,
               let apparent = values.fileSize,
               let allocated = values.fileAllocatedSize,
               SparseFileGuard.couldBeSparse(apparentBytes: Int64(apparent),
                                             allocatedBytes: Int64(allocated)),
               let hit = SparseFileGuard.inspect(url: url, relativePath: relativeForFilter) {
                result.sparseFileHits.append(hit)
                if let pattern = excludePattern(for: relativeForFilter, isDirectory: false) {
                    result.transientExcludePatterns.append(pattern)
                }
                continue
            }

            // ── Dataless iCloud placeholder ──
            // Recorded AFTER every skip branch above, so the set only ever contains
            // files this run will actually read (and therefore materialize). A file
            // rclone never touches is never faulted down, and evicting it afterwards
            // would be gratuitous churn.
            if options.recordDatalessICloudItems,
               !isDir,
               values.ubiquitousItemDownloadingStatus == .notDownloaded {
                result.datalessICloudItems.append(url.standardizedFileURL)
            }

            // ── External symlink / alias target ──
            // We only resolve if the user asked for this — resolution is expensive
            // (a stat() on the target) and unnecessary for backups that won't follow.
            if options.collectExternalSymlinks,
               (values.isSymbolicLink == true || values.isAliasFile == true) {
                // A POSIX symlink is a symlink first: on current macOS
                // `isAliasFile` is also true for one, and sending it down the
                // bookmark path (which only reads Finder alias files) silently
                // dropped every symlink target from follow-once.
                if let target = resolveLinkTarget(url, isAlias: values.isSymbolicLink != true && values.isAliasFile == true) {
                    let targetPath = target.standardizedFileURL.path
                    // Is the target outside the source tree?
                    let isInsideSource = targetPath == sourcePath || targetPath.hasPrefix(sourcePrefix)
                    if !isInsideSource {
                        // Is it covered by another sync's source?
                        let alreadyCovered = otherCoverage.contains { coveragePrefix in
                            targetPath == String(coveragePrefix.dropLast()) || targetPath.hasPrefix(coveragePrefix)
                        }
                        if !alreadyCovered {
                            // Resolve whether the target is a directory or file.
                            var isDir: ObjCBool = false
                            let exists = FileManager.default.fileExists(atPath: targetPath, isDirectory: &isDir)
                            if exists {
                                result.externalSymlinkTargets.append(ExternalSymlinkTarget(
                                    linkPath: url.path,
                                    targetPath: targetPath,
                                    targetIsDirectory: isDir.boolValue
                                ))
                            }
                        }
                    }
                }
                // We never descend into a symlink even when the enumerator wouldn't
                // anyway — keeps the loop body's mental model simple.
                continue
            }
        }

        // Folders macOS refused. The walk deliberately continued past them; recording them is what
        // lets a run say "this backup does not include X" instead of quietly omitting it.
        result.permissionDeniedPaths = deniedPaths.all
        if !result.permissionDeniedPaths.isEmpty {
            // "item(s)", not "folder(s)": this set now also carries individual
            // files the sandbox refuses to open, not just unlistable directories.
            print("⚠️ SyncPreScan: \(result.permissionDeniedPaths.count) item(s) denied by macOS — "
                  + result.permissionDeniedPaths.map(\.path).joined(separator: ", "))
        }

        return result
    }

    // MARK: - Helpers

    /// Read `volumeIdentifierKey` for a URL. Returns nil on failure.
    private static func volumeIdentifier(of url: URL) -> AnyHashable? {
        let values = try? url.resourceValues(forKeys: [.volumeIdentifierKey])
        guard let id = values?.volumeIdentifier else { return nil }
        // volumeIdentifier is `Any?`; we need it to be hashable so we wrap it.
        return id as? AnyHashable
    }

    /// Compare two volume identifiers. They come back as opaque values from
    /// URLResourceValues; we compare via Hashable-equality, falling back to ObjC isEqual.
    private static func areVolumesEqual(_ a: Any, _ b: Any) -> Bool {
        if let ah = a as? AnyHashable, let bh = b as? AnyHashable {
            return ah == bh
        }
        if let ao = a as? NSObject, let bo = b as? NSObject {
            return ao.isEqual(bo)
        }
        return false
    }

    /// Convert an absolute file URL under `source` into a path relative to source
    /// for use in rclone filter patterns. rclone patterns are slash-separated and
    /// have no leading slash.
    private static func relativeRclonePath(of url: URL, under source: URL) -> String {
        // FileManager.enumerator(at:options: .producesRelativePathURLs) gives us
        // url.relativePath already — but it may be empty for the root itself, or
        // include a leading "./". Handle both.
        let rel = url.relativePath
        if rel.isEmpty || rel == "." { return "" }
        if rel.hasPrefix("./") { return String(rel.dropFirst(2)) }
        // Fallback: derive from full paths.
        let full = url.standardizedFileURL.path
        let base = source.standardizedFileURL.path
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        if full.hasPrefix(basePrefix) {
            return String(full.dropFirst(basePrefix.count))
        }
        return rel
    }

    /// Build an rclone exclude pattern for a path. Directories get `/**` appended so
    /// the whole subtree is filtered; files match exactly.
    private static func excludePattern(for relativePath: String, isDirectory: Bool) -> String? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return isDirectory ? "\(trimmed)/**" : trimmed
    }

    /// Enter Space's own File Provider domain(s) mount the user's remotes under
    /// ~/Library/CloudStorage/EnterSpace-<domain>. For a home-folder source that
    /// tree IS the destination — walking it enumerates the entire remote over the
    /// network. Prune it unconditionally, independent of user filters.
    private static func isEnterSpaceFileProviderDomain(_ relativePath: String) -> Bool {
        guard relativePath.hasPrefix("Library/CloudStorage/") else { return false }
        // Matches the domain directory itself and (defensively) anything under it.
        return relativePath.dropFirst("Library/CloudStorage/".count).hasPrefix("EnterSpace-")
    }

    /// Resolve a symlink or macOS alias to its real target URL.
    /// Returns nil if the target can't be resolved (broken link, permission, etc.).
    private static func resolveLinkTarget(_ url: URL, isAlias: Bool) -> URL? {
        if isAlias {
            // macOS aliases resolve via the bookmark API. resolvingBookmarkData
            // with .withoutUI ensures we never block on a user prompt.
            do {
                let data = try URL.bookmarkData(withContentsOf: url)
                var stale = false
                let resolved = try URL(
                    resolvingBookmarkData: data,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                return resolved
            } catch {
                return nil
            }
        } else {
            // POSIX symlink — use destinationOfSymbolicLink which returns just the
            // string target (may be relative). Resolve relative to the link's parent.
            do {
                let dest = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                if dest.hasPrefix("/") {
                    return URL(fileURLWithPath: dest)
                }
                let parent = url.deletingLastPathComponent()
                return parent.appendingPathComponent(dest).standardizedFileURL
            } catch {
                return nil
            }
        }
    }
}

// MARK: - Cancellation

/// Thread-safe cancellation flag bridging a Swift-concurrency cancellation handler
/// to the synchronous walk (which runs on a plain dispatch queue).
final class PreScanCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

// MARK: - Filter-based pruning

/// Compiles a sync's exclude filter patterns (rclone grammar) into matchers the
/// pre-scan walk uses to prune whole subtrees.
///
/// Semantics follow rclone closely enough for pruning to be SAFE rather than exact:
///   - We only prune on EXCLUDE rules, so a pruned directory is one rclone will not
///     transfer from anyway. A pattern we fail to match just means extra walking.
///   - A directory is pruned when an exclude pattern of the form `X/**` matches it
///     (the entire subtree is excluded), UNLESS an include rule's literal prefix
///     points inside that directory — rclone rules are ordered and an include can
///     re-admit part of an excluded tree.
///   - rclone anchoring: a leading `/` anchors to the source root; otherwise the
///     pattern matches at any path-element boundary.
struct FilterPruner {
    private let dirPruneRegexes: [NSRegularExpression]
    private let fileExcludeRegexes: [NSRegularExpression]
    /// Literal (wildcard-free) prefixes of include patterns, used to veto pruning.
    private let includeLiteralPrefixes: [String]

    init(excludePatterns: [String], includePatterns: [String]) {
        var dirRegexes: [NSRegularExpression] = []
        var fileRegexes: [NSRegularExpression] = []

        for raw in excludePatterns {
            let pattern = raw.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty else { continue }

            if pattern.hasSuffix("/**") {
                // Subtree exclusion — the directory itself can be pruned.
                let dirPart = String(pattern.dropLast(3))
                if let re = FilterPruner.compile(rclonePattern: dirPart) {
                    dirRegexes.append(re)
                }
            } else if let re = FilterPruner.compile(rclonePattern: pattern) {
                // File (or exact-path) exclusion.
                fileRegexes.append(re)
            }
        }

        self.dirPruneRegexes = dirRegexes
        self.fileExcludeRegexes = fileRegexes
        self.includeLiteralPrefixes = includePatterns.compactMap { raw in
            let pattern = raw.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty else { return nil }
            // Take the literal prefix up to the first wildcard character, then trim
            // back to the last complete path element so partial names don't mismatch.
            let stripped = pattern.hasPrefix("/") ? String(pattern.dropFirst()) : pattern
            guard let wildcardIdx = stripped.firstIndex(where: { "*?[{".contains($0) }) else {
                return stripped
            }
            let literal = stripped[..<wildcardIdx]
            guard let lastSlash = literal.lastIndex(of: "/") else { return "" }
            return String(literal[..<lastSlash])
        }
    }

    /// True when `relativeDirPath` (no trailing slash) is wholly excluded and safe to skip.
    func shouldPruneDirectory(_ relativeDirPath: String) -> Bool {
        guard !relativeDirPath.isEmpty else { return false }
        guard dirPruneRegexes.contains(where: { $0.wholeMatch(relativeDirPath) }) else {
            return false
        }
        // Veto: an include rule targets something inside this directory.
        let dirPrefix = relativeDirPath + "/"
        for includePrefix in includeLiteralPrefixes {
            // Empty prefix = include pattern starts with a wildcard → could match
            // anywhere → never prune.
            if includePrefix.isEmpty { return false }
            if includePrefix.hasPrefix(dirPrefix) || includePrefix == relativeDirPath {
                return false
            }
        }
        return true
    }

    /// True when a non-directory entry is excluded by an exact/file pattern.
    func matchesExcludedFile(_ relativePath: String) -> Bool {
        guard !relativePath.isEmpty else { return false }
        return fileExcludeRegexes.contains(where: { $0.wholeMatch(relativePath) })
    }

    /// Translate an rclone glob into a full-path regex.
    ///   `**` → `.*`   `*` → `[^/]*`   `?` → `[^/]`   everything else literal.
    /// Leading `/` anchors at the root; otherwise the pattern may match starting at
    /// any path-element boundary (rclone's unanchored behaviour).
    private static func compile(rclonePattern: String) -> NSRegularExpression? {
        let anchored = rclonePattern.hasPrefix("/")
        var body = anchored ? String(rclonePattern.dropFirst()) : rclonePattern

        // A leading `**/` means "zero or more directories" in rclone — including
        // none, so `**/.Trash` must also match a root-level `.Trash`. Fold it into
        // the optional any-depth prefix instead of translating it literally (which
        // would demand at least one slash).
        var anyDepthPrefix = !anchored
        if body.hasPrefix("**/") {
            body = String(body.dropFirst(3))
            anyDepthPrefix = true
        }

        var regex = ""
        var index = body.startIndex
        while index < body.endIndex {
            let ch = body[index]
            if ch == "*" {
                let next = body.index(after: index)
                if next < body.endIndex, body[next] == "*" {
                    regex += ".*"
                    index = body.index(after: next)
                    continue
                }
                regex += "[^/]*"
            } else if ch == "?" {
                regex += "[^/]"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
            index = body.index(after: index)
        }

        let full = anyDepthPrefix ? "^(?:.*/)?\(regex)$" : "^\(regex)$"
        return try? NSRegularExpression(pattern: full)
    }
}

extension FilterPruner {
    /// True when a changed file's relative path is excluded — either the file itself
    /// matches an exclude rule, or any ancestor directory is subtree-excluded.
    /// Used by the file-change fast path (executeSyncForChangedPaths), which must
    /// apply filters client-side: rclone's operations/copyfile ignores `_filter`.
    func excludesChangedFile(_ relativePath: String) -> Bool {
        // Enter Space's own state never travels, whatever include rules say
        // (an include can veto pruning below; it must not veto this).
        if ScheduledSync.isAppState(relativePath) { return true }
        if matchesExcludedFile(relativePath) { return true }
        var prefix = ""
        for component in relativePath.split(separator: "/").dropLast() {
            prefix = prefix.isEmpty ? String(component) : prefix + "/" + String(component)
            if shouldPruneDirectory(prefix) { return true }
        }
        return false
    }
}

/// Remembers which directories are excluded, so a window of tens of thousands of changed
/// paths asks each directory once instead of once per file. `excludesChangedFile` re-tested
/// every ancestor of every changed file against every directory pattern; on a busy folder
/// that held the app at ~95% CPU for minutes (macOS logged a CPU-resource report for it).
/// The answers are identical to `FilterPruner.excludesChangedFile`; only repeated work goes.
/// Not thread-safe: one instance per scan loop.
final class CachedChangedPathFilter {
    private let pruner: FilterPruner
    /// directory (relative, no trailing slash) -> that directory or any ancestor is pruned
    private var directoryExcluded: [String: Bool] = [:]

    init(_ pruner: FilterPruner) { self.pruner = pruner }

    func excludesChangedFile(_ relativePath: String) -> Bool {
        if ScheduledSync.isAppState(relativePath) { return true }
        if pruner.matchesExcludedFile(relativePath) { return true }
        guard let slash = relativePath.lastIndex(of: "/") else { return false }
        return isDirectoryExcluded(String(relativePath[..<slash]))
    }

    private func isDirectoryExcluded(_ directory: String) -> Bool {
        if let known = directoryExcluded[directory] { return known }
        var excluded = pruner.shouldPruneDirectory(directory)
        if !excluded, let slash = directory.lastIndex(of: "/") {
            excluded = isDirectoryExcluded(String(directory[..<slash]))
        }
        directoryExcluded[directory] = excluded
        return excluded
    }
}

private extension NSRegularExpression {
    func wholeMatch(_ string: String) -> Bool {
        let range = NSRange(string.startIndex..<string.endIndex, in: string)
        return firstMatch(in: string, options: [], range: range) != nil
    }
}
