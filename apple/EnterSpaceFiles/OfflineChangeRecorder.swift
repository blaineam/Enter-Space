//
//  OfflineChangeRecorder.swift
//  EnterSpaceFiles
//
//  Ties the extension's create / modify / delete operations to the offline
//  change journal (EnterSpaceShared/OfflineChangeJournal.swift):
//
//    - an operation that fails in a way the system retries is journaled (the
//      system keeps the change and runs it again; the journal remembers that
//      it was tried, when, and against which version);
//    - an operation that succeeds as asked is forgotten;
//    - a remote that just failed as unreachable is not asked again for a short
//      while (FileProviderLogic.ReachabilityMemory): the operation fails at
//      once with the same retryable error instead of holding a thread for
//      the minutes rclone takes to give up;
//    - when a remote that had changes waiting answers again, the system is
//      told the error is over so it runs them now rather than on its own
//      back-off.
//

@preconcurrency import FileProvider
import os.log

private typealias OSLogger = os.Logger

/// One operation's journal bookkeeping. A class, because the operation's
/// identifier is often only known after its completion wrapper was built.
final class OfflineChangeContext: @unchecked Sendable {
    private let lock = NSLock()
    private var _kind: OfflineChange.Kind
    private var _identifier: String?
    private var _target: String?
    private var _isFolder = false
    private var _baseModTime: String?
    private var _baseSize: Int64?
    private var _size: Int64?
    /// Operations that are acknowledged without touching the service (lock
    /// markers, system files, paths inside a package) are never journaled.
    private var _tracked = false

    init(kind: OfflineChange.Kind) {
        _kind = kind
    }

    func track(kind: OfflineChange.Kind? = nil, identifier: String, target: String? = nil, isFolder: Bool,
               baseModTime: String? = nil, baseSize: Int64? = nil, size: Int64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let kind { _kind = kind }
        _identifier = identifier
        _target = target ?? _target
        _isFolder = isFolder
        _baseModTime = baseModTime ?? _baseModTime
        _baseSize = baseSize ?? _baseSize
        _size = size ?? _size
        _tracked = true
    }

    var remote: String? {
        lock.lock()
        defer { lock.unlock() }
        return _identifier.map { FileProviderLogic.remoteComponent(of: $0) }
    }

    /// The pending journal entry for this operation: non-nil means this run is a replay.
    var replayEntry: OfflineChange? {
        lock.lock()
        let (tracked, kind, identifier) = (_tracked, _kind, _identifier)
        lock.unlock()
        guard tracked, let identifier else { return nil }
        return OfflineChangeJournal.shared.pendingEntry(kind: kind, identifier: identifier)
    }

    /// The operation is finished but not as asked.
    func recordOutcome(_ state: OfflineChange.State, note: String) {
        lock.lock()
        let (tracked, kind, identifier) = (_tracked, _kind, _identifier)
        lock.unlock()
        guard tracked, let identifier else { return }
        OfflineChangeJournal.shared.recordOutcome(kind: kind, identifier: identifier, state: state, note: note)
    }

    /// Called from the operation's completion wrapper with its result.
    func finished(error: Error?) {
        lock.lock()
        let (tracked, kind, identifier, target, isFolder) = (_tracked, _kind, _identifier, _target, _isFolder)
        let (baseModTime, baseSize, size) = (_baseModTime, _baseSize, _size)
        lock.unlock()
        guard tracked, let identifier else { return }
        let remote = FileProviderLogic.remoteComponent(of: identifier)
        let journal = OfflineChangeJournal.shared

        guard let error else {
            journal.resolve(kind: kind, identifier: identifier)
            OfflineChangeRecorder.remoteAnswered(remote)
            return
        }
        let ns = error as NSError
        // A fail-fast answer is the memory talking, not the remote: it must
        // not renew the memory, or the remote would never be asked again.
        let failedFast = ns.userInfo[OfflineChangeRecorder.failFastKey] as? Bool == true
        if !failedFast, FileProviderLogic.isRemoteUnreachable(error) { OfflineServing.noteUnreachable(remote) }
        if OfflineReplay.leavesChangePending(domain: ns.domain, code: ns.code) {
            journal.recordFailure(kind: kind, identifier: identifier, targetIdentifier: target, isFolder: isFolder,
                                  baseModTime: baseModTime, baseSize: baseSize, size: size,
                                  error: OfflineChangeRecorder.describe(error))
            OfflineChangeRecorder.changesAreWaiting(for: remote)
        } else {
            // A refusal ends it: if it was waiting, say how it ended.
            journal.recordOutcome(kind: kind, identifier: identifier, state: .refused, note: OfflineChangeRecorder.describe(error))
        }
    }
}

enum OfflineChangeRecorder {

    private static let logger = OSLogger(subsystem: "com.blainemiller.ReSpace.FPE", category: "OfflineChanges")
    private static let lock = NSLock()
    /// Remotes with a journaled change this process knows of.
    private static var waitingRemotes = Set<String>()
    private static var lastNudge = Date.distantPast

    /// Diagnostic trace of the versions operations are given, at a level the
    /// log keeps (the extension's .info lines are not persisted). Only in a
    /// build made for the QA variant.
    static func trace(_ message: @autoclosure () -> String) {
        #if ES_FSKIT_TEST
        let text = message()
        logger.notice("🔬 \(LogRedaction.text(text), privacy: .public)")
        #endif
    }

    /// The extension's domain (set when it starts).
    nonisolated(unsafe) static var domain: NSFileProviderDomain?

    /// Marks the error a fail-fast answer returns.
    static let failFastKey = "ESFailFast"

    /// App Group flag the app reads to know there is something to show (and to
    /// nudge the system) without opening the journal.
    static let waitingFlagKey = "fpeOfflineChangesWaiting"

    /// What went wrong, for the journal: rclone's own words when the error carries them.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let said = ns.userInfo[FileProviderLogic.rcloneErrorTextKey] as? String { return said }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return underlying.localizedDescription }
        return error.localizedDescription
    }

    static func changesAreWaiting(for remote: String) {
        lock.lock()
        waitingRemotes.insert(remote)
        lock.unlock()
        SharedData.defaultsGroup?.set(true, forKey: waitingFlagKey)
    }

    /// The remote answered an operation. If changes were waiting on it, tell
    /// the system the errors they failed with are over, so it runs them now.
    static func remoteAnswered(_ remote: String) {
        OfflineServing.noteReachable(remote)
        lock.lock()
        let wasWaiting = waitingRemotes.remove(remote) != nil
        let due = wasWaiting && Date().timeIntervalSince(lastNudge) > 5
        if due { lastNudge = Date() }
        lock.unlock()
        guard due, let domain else { return }
        retryWaitingChanges(domain: domain)
    }

    /// Ask the system to run the operations that failed as "not connected".
    /// They are item-level URL errors (see FileProviderLogic.transientItemError);
    /// the File Provider codes are resolved too, for operations that failed
    /// before those were made item-level.
    static func retryWaitingChanges(domain: NSFileProviderDomain) {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        logger.notice("🔁 a remote with changes waiting answered: asking the system to run them")
        OfflineServing.queue.async {
            for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut] {
                manager.signalErrorResolved(NSError(domain: NSURLErrorDomain, code: code)) { _ in }
            }
            for code: NSFileProviderError.Code in [.serverUnreachable, .cannotSynchronize] {
                manager.signalErrorResolved(NSFileProviderError(code)) { _ in }
            }
            if OfflineChangeJournal.shared.pending.isEmpty {
                SharedData.defaultsGroup?.set(false, forKey: waitingFlagKey)
            }
        }
    }

    /// At extension start: the journal may hold changes from an earlier
    /// process. Remember their remotes, so the first answer from one of them
    /// triggers the retry.
    static func loadWaitingRemotes() {
        let pending = OfflineChangeJournal.shared.pending
        OfflineChangeJournal.shared.prune()
        guard !pending.isEmpty else {
            SharedData.defaultsGroup?.set(false, forKey: waitingFlagKey)
            return
        }
        lock.lock()
        for change in pending { waitingRemotes.insert(change.remote) }
        lock.unlock()
        SharedData.defaultsGroup?.set(true, forKey: waitingFlagKey)
    }

    /// The version the system held for `identifier` when a change to it that
    /// is still waiting was first tried. nil when nothing is waiting on it (the
    /// usual case: no store is opened then).
    static func waitingBase(for identifier: String) -> (modTime: String, size: Int64?, isFolder: Bool)? {
        for kind in [OfflineChange.Kind.modify, .delete, .rename, .move] {
            if let entry = OfflineChangeJournal.shared.pendingEntry(kind: kind, identifier: identifier),
               let modTime = entry.baseModTime {
                return (modTime, entry.baseSize, entry.isFolder)
            }
        }
        return nil
    }

    /// A mutating operation for a remote that failed as unreachable moments
    /// ago: fail it now with the retryable error. True when it was failed.
    static func failFastIfUnreachable(_ context: OfflineChangeContext, complete: (Error) -> Void) -> Bool {
        guard let remote = context.remote, OfflineServing.isUnreachable(remote) else { return false }
        complete(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [failFastKey: true]))
        return true
    }

    /// Whether this operation must ask the service what it holds before it
    /// acts: a replay always; a first attempt whenever the remote has not
    /// answered in the last few seconds. An operation begun while a remote is
    /// away keeps retrying inside rclone and can land after it returns, over
    /// whatever changed there, so "try it and see" is not safe for a delete,
    /// a rename or an upload onto a new name.
    static func mustAskFirst(_ context: OfflineChangeContext, replay: Bool) -> Bool {
        if replay { return true }
        guard let remote = context.remote else { return false }
        return !OfflineServing.answeredRecently(remote)
    }

    /// The retryable error for an operation that did not act because the
    /// service could not be asked what it holds.
    static func cannotAskError(_ underlying: Error? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: String(localized: "The storage could not be reached. Your change is kept and will be sent when it can.")]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: info)
    }

    /// The service's copy of a file, for a replay's conflict check. nil when it
    /// is not there; throws when the service could not be asked.
    static func serverState(remote: String, path: String) throws -> FileProviderVersioning.ServerState? {
        let info = try DirectRcloneInterface.shared.getFileInfoSync(remote: remote, path: path)
        guard info["exists"] as? Bool == true else {
            // "Does not exist" is also what an unreachable service looks like
            // to that call: make sure before treating the file as gone.
            try DirectRcloneInterface.shared.confirmMissingSync(remote: remote, path: path)
            return nil
        }
        return .init(modTime: info["modTime"] as? String ?? "", size: (info["size"] as? NSNumber)?.int64Value ?? -1)
    }
}
