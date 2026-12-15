//
//  SyncFailureClassifier.swift
//  EnterSpace
//
//  One place that decides what a failed sync run MEANS, and therefore
//  whether the person who owns this Mac can do anything about it.
//
//  The rule this file exists to enforce: a notification is only justified
//  when the owner can act on it. A destination that is offline for one
//  scheduled run, a keychain that is locked because the screen is locked, a
//  volume that isn't plugged in, a backend that is throttling — none of
//  those are the owner's to fix, and interrupting them about it teaches
//  them to ignore every notification the app ever sends. Those retry
//  quietly and only speak up once they have persisted long enough to be
//  real (see `ScheduledSync.FailureStreak`).
//
//  The classifier is deliberately biased toward "environmental". An
//  UNRECOGNISED error is environmental, not actionable — see
//  `SyncFailureKind.unknown`. That bias is the answer to "will a macOS
//  update start nagging me?": a new OS release that renames an error, adds
//  a newly-protected system path, or re-locks a keychain item cannot invent
//  a string that makes this app interrupt its owner. It can only add
//  another quiet retry. Nothing is swallowed, though — every classification
//  is stored on the sync, shown in its status row, and counted toward the
//  sustained-failure streak, so a genuinely new failure mode that persists
//  still surfaces on its own within a week.
//

import Foundation

/// What went wrong with a sync run, reduced to the smallest set of
/// outcomes that produce genuinely different advice.
///
/// The `String` raw values are persisted inside `ScheduledSync`; never
/// rename one without a migration.
enum SyncFailureKind: String, Codable, CaseIterable, Sendable {

    // MARK: Actionable — only the owner can clear these

    /// Credentials the owner supplied are rejected or expired: an OAuth
    /// refresh token that was revoked, an app password that was rotated, a
    /// key that no longer opens the door.
    case credentials

    /// The destination is full, or the account is over its plan's quota.
    case quotaExhausted

    /// The remote this sync points at is not in the rclone config, or is
    /// configured in a way rclone refuses to load.
    case destinationMissing

    /// A path the OWNER chose no longer exists. Distinct from
    /// `volumeUnavailable` (a drive that will come back when reconnected)
    /// and from `permissionDenied` (a path that exists but is off-limits).
    case pathMissing

    // MARK: Environmental — retry quietly, notify only if sustained

    /// No usable network: no route, DNS failure, airplane mode, captive
    /// portal.
    case networkUnreachable

    /// The network is fine but the destination isn't answering: connection
    /// refused or reset, TLS handshake timeout, 5xx from the backend.
    case destinationOffline

    /// The keychain refused the read rather than answering it —
    /// `errSecInteractionNotAllowed` (-25308) and friends. Happens whenever
    /// the machine is locked, and after an OS upgrade until the first
    /// unlock.
    case keychainLocked

    /// The filesystem said no on a path that is not the owner's to grant:
    /// system-managed directories, another app's container, a TCC-protected
    /// location. An OS upgrade routinely adds more of these.
    case permissionDenied

    /// The backend is throttling: HTTP 429, "too many requests", an
    /// explicit rate-limit message, or a transfer that has degraded into
    /// uselessness while bytes remain outstanding.
    case rateLimited

    /// A volume the sync needs is unmounted, ejected, or wedged (an FSKit
    /// or network mount answering `EIO` for every stat).
    case volumeUnavailable

    /// The run did not finish and did not fail: the machine slept, the app
    /// was terminated, the rclone RC server restarted and the job vanished.
    /// Its outcome is genuinely unknown, so the next scheduled run repeats
    /// it.
    case interrupted

    /// Nothing matched. Treated as ENVIRONMENTAL on purpose — see the file
    /// header. A new failure mode is quiet on its first occurrence and
    /// surfaces through the sustained-failure streak if it persists.
    /// rclone called a transfer corrupted without ever having two hashes to
    /// compare: the DESTINATION returned an empty checksum. Not a data fault.
    case checksumUnavailable

    case unknown

    /// Whether the owner can actually do something about this right now.
    ///
    /// Only `true` for problems whose fix is a decision the owner makes:
    /// re-authenticate, buy space, repair a remote, re-pick a folder.
    /// Everything else — including `unknown` — waits for the streak.
    var isActionable: Bool {
        switch self {
        case .credentials, .quotaExhausted, .destinationMissing, .pathMissing:
            return true
        // `.checksumUnavailable` is deliberately NOT actionable. The owner CAN
        // fix it — one toggle — but this flag is the notification policy, and
        // actionable means "interrupt on the first occurrence". Interrupting
        // someone about a verification that could not run, on a transfer that
        // succeeded, is the nagging this split exists to prevent. It waits for
        // the streak like every other environmental kind, and the sync row
        // still carries its badge in the meantime.
        case .networkUnreachable, .destinationOffline, .keychainLocked,
             .permissionDenied, .rateLimited, .volumeUnavailable,
             .interrupted, .checksumUnavailable, .unknown:
            return false
        }
    }

    /// Short label for a status row. Localized: this is user-visible.
    var shortDescription: String {
        switch self {
        case .credentials:        return String(localized: "Sign-in needed")
        case .quotaExhausted:     return String(localized: "Destination full")
        case .destinationMissing: return String(localized: "Destination missing")
        case .pathMissing:        return String(localized: "Folder missing")
        case .networkUnreachable: return String(localized: "No network")
        case .destinationOffline: return String(localized: "Destination offline")
        case .keychainLocked:     return String(localized: "Keychain locked")
        case .permissionDenied:   return String(localized: "Permission denied")
        case .rateLimited:        return String(localized: "Rate limited")
        case .volumeUnavailable:  return String(localized: "Drive unavailable")
        case .interrupted:        return String(localized: "Run interrupted")
        case .checksumUnavailable:
            return String(localized: "Can't verify transfers")
        case .unknown:            return String(localized: "Unrecognized error")
        }
    }

    /// What the owner should DO. Empty when there is nothing to do, which
    /// is precisely why those kinds never interrupt anyone.
    ///
    /// Notification bodies are built from this, so it must name an action,
    /// not restate the problem.
    var advice: String {
        switch self {
        case .checksumUnavailable:
            return String(localized: "This destination doesn't report checksums, so the transfer can't be verified after it completes — the files themselves are fine. Turn on “Ignore checksum” in this sync's settings to stop the false failures.")
        case .credentials:
            return String(localized: "Open this sync's remote in Settings and sign in again.")
        case .quotaExhausted:
            return String(localized: "Free up space at the destination, or upgrade its storage plan.")
        case .destinationMissing:
            return String(localized: "The remote this sync writes to is no longer in your configuration. Re-add it, or point the sync somewhere else.")
        case .pathMissing:
            return String(localized: "The folder this sync uses no longer exists. Choose a new one in the sync's settings.")
        case .networkUnreachable:
            return String(localized: "Reconnect to a network. The sync will resume on its own.")
        case .destinationOffline:
            return String(localized: "The destination isn't answering. The sync will keep retrying on its own.")
        case .keychainLocked:
            return String(localized: "Unlock this Mac. The sync will resume on its own.")
        case .permissionDenied:
            return String(localized: "Grant Enter Space access to this location in System Settings, or exclude it from the sync.")
        case .rateLimited:
            return String(localized: "The destination is throttling transfers. Lower this sync's TPS Limit, or let it retry later.")
        case .volumeUnavailable:
            return String(localized: "Reconnect the drive this sync uses. The sync will resume on its own.")
        case .interrupted:
            return String(localized: "The run didn't finish. The next scheduled run will pick it up.")
        case .unknown:
            return String(localized: "Open the sync's history to see the full error.")
        }
    }
}

/// Turns an error string into a `SyncFailureKind`.
///
/// Pure and stateless so it can be tested against a table of real strings
/// harvested from the logs and from rclone's own error paths.
enum SyncFailureClassifier {

    /// Classify a failure from its message plus whatever structure we have.
    ///
    /// - Parameters:
    ///   - text: the error text — rclone's `lastError`, an `NSError`'s
    ///     `localizedDescription`, or a job-level summary.
    ///   - sourcePath: the sync's LOCAL source path, when it has one. Used
    ///     only to tell "the folder you chose is gone" apart from "a drive
    ///     isn't plugged in" and "that path was never yours to read".
    /// True when rclone reported "corrupted on transfer" with an EMPTY
    /// destination hash — it compared a real source checksum against nothing.
    ///
    /// Not a data fault, and not something the bytes did. Some backends cannot
    /// produce a checksum at all: rclone's SFTP support runs `md5sum` over the
    /// SSH connection because the protocol carries no hash, so a server that
    /// refuses to run commands returns "" for every file, forever. The transfer
    /// succeeded; only the verification is impossible.
    ///
    /// Deliberately narrow. Two DIFFERENT non-empty hashes is a real mismatch
    /// and must keep failing loudly — that is the one error in this file the
    /// owner most needs to be told about. Only the empty-destination form is
    /// reclassified, because it proves rclone had nothing to compare.
    static func isMissingDestinationChecksum(errorText: String) -> Bool {
        guard errorText.localizedCaseInsensitiveContains("corrupted on transfer") else { return false }
        guard let vs = errorText.range(of: "vs dst(") else { return false }
        guard let close = errorText.range(of: ")", range: vs.upperBound..<errorText.endIndex) else { return false }
        return errorText[close.upperBound...]
            .trimmingCharacters(in: .whitespaces)
            .hasPrefix("\"\"")
    }

    /// Marker attached to failures that came from Enter Space's OWN loopback
    /// rclone RC server rather than from the sync's remote.
    ///
    /// The two are indistinguishable by status code alone — both say `401` —
    /// but they call for opposite advice, so the emitter has to say which it
    /// is. Kept lowercase because `classify` matches against a lowercased
    /// copy, and deliberately bracketed so it cannot occur in a backend's
    /// own error text.
    static let rcLoopbackMarker = "[rc-loopback]"

    static func classify(_ text: String?, sourcePath: String? = nil) -> SyncFailureKind {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unknown
        }
        let s = text.lowercased()

        // 0. A "corruption" rclone never had the evidence for. Checked FIRST:
        //    the text contains "corrupted on transfer", which every rule below
        //    would otherwise read as a hard data fault.
        if isMissingDestinationChecksum(errorText: text) { return .checksumUnavailable }

        // ORDER MATTERS. Each group is checked before groups whose
        // substrings it could otherwise be captured by — "rate limit
        // exceeded" must not be read as a quota, and "quota" must not be
        // read as a credential problem.

        // 1. Keychain refusals. Checked first because they are the single
        //    most common environmental failure on a Mac that locks its
        //    screen, and because -25308 appears verbatim in the log.
        if s.contains("-25308")
            || s.contains("errsecinteractionnotallowed")
            || s.contains("interactionnotallowed")
            || s.contains("-25300 ")            // errSecItemNotFound in a keychain context
            || s.contains("user interaction is not allowed")
            || s.contains("keychain is locked")
            || s.contains("the keychain refused") {
            return .keychainLocked
        }

        // 2. Throttling. Before quota: backends say "rate limit exceeded"
        //    and "userRateLimitExceeded", both of which contain "exceeded".
        if isRateLimited(s) { return .rateLimited }

        // 3. Storage exhaustion.
        if s.contains("quota")
            || s.contains("no space left")
            || s.contains("not enough space")
            || s.contains("insufficient space")
            || s.contains("insufficient storage")
            || s.contains("enospc")
            || s.contains("disk full")
            || s.contains("storage full")
            || s.contains("out of storage")
            || containsHTTPStatus(s, "507") {              // WebDAV Insufficient Storage
            return .quotaExhausted
        }

        // 3.5 The app's OWN control plane, not the owner's remote.
        //
        //    Enter Space drives rclone through an in-process RC server over
        //    HTTP Basic on loopback, and that server rejects us whenever the
        //    shared password rolls while a request is in flight. The text that
        //    comes back is a bare `401 Unauthorized`, which rule 4 below reads
        //    as the owner's credentials being bad — surfacing "Sign-in needed"
        //    and sending them to re-authenticate a remote that never failed.
        //    In the log this was found in, a Home→NAS backup showed exactly
        //    that while its SSH key was fine and the run had already moved
        //    815 MB.
        //
        //    It is `.interrupted` for the same reason a vanished job is: the
        //    run's outcome is unknown and the next scheduled run repeats it.
        //    Environmental, so it stays quiet unless it persists.
        //
        //    Checked BEFORE rule 4 because the marker travels WITH a 401 that
        //    rule would otherwise claim.
        if s.contains(rcLoopbackMarker) {
            return .interrupted
        }

        // 4. Credentials. Kept narrow: broad words like "denied" belong to
        //    permissions, and a bare 403 from a throttling backend was
        //    already claimed above.
        if containsHTTPStatus(s, "401")
            || s.contains("unauthorized")
            || s.contains("unauthenticated")
            || s.contains("authentication failed")
            || s.contains("authentication required")
            || s.contains("auth failed")
            || s.contains("invalid credentials")
            || s.contains("bad credentials")
            || s.contains("invalid_grant")
            || s.contains("invalid_client")
            || s.contains("invalid_token")
            || s.contains("token expired")
            || s.contains("expired token")
            || s.contains("token has expired")
            || s.contains("refresh token")
            || s.contains("couldn't fetch token")
            || s.contains("failed to get token")
            || s.contains("oauth")
            || s.contains("login failed")
            || s.contains("password is incorrect")
            || s.contains("incorrect password") {
            return .credentials
        }

        // 5. A remote that isn't configured. rclone's wording for this has
        //    changed across versions; all the historical spellings are here.
        if s.contains("didn't find section in config file")
            || s.contains("did not find section in config file")
            || s.contains("didn't find backend called")
            || s.contains("did not find backend called")
            || s.contains("unknown remote")
            || s.contains("not found in config")
            || s.contains("failed to load config")
            || s.contains("config file not found")
            || s.contains("unknown backend")
            || s.contains("remote not found") {
            return .destinationMissing
        }

        // 6. A volume that isn't there. Checked before the generic
        //    "no such file" test so an unplugged drive is never reported as
        //    a folder the owner deleted.
        //
        //    `Input/output error` on /Volumes is the wedged-mount
        //    signature: the mount point still exists, so every stat answers
        //    EIO rather than ENOENT. The owner's stranded FSKit volume
        //    produced exactly this, 56 times in a week.
        if mentionsVolume(s) {
            if s.contains("input/output error")
                || s.contains("nsposixerrordomain code=5")
                || s.contains("no such file")
                || s.contains("not mounted")
                || s.contains("device not configured")
                || s.contains("resource temporarily unavailable")
                || s.contains("permission denied")
                || s.contains("operation not permitted")
                || s.contains("directory not found")
                || s.contains("does not exist") {
                return .volumeUnavailable
            }
        }
        if s.contains("volume not mounted")
            || s.contains("not mounted")
            || s.contains("no such volume")
            || s.contains("disk not available")
            || s.contains("device not configured") {
            return .volumeUnavailable
        }

        // 7. No usable network.
        if s.contains("network is unreachable")
            || s.contains("network is down")
            || s.contains("no route to host")
            || s.contains("the internet connection appears to be offline")
            || s.contains("nsurlerrordomain code=-1009")
            || s.contains("nsurlerrordomain code=-1005")
            || s.contains("no such host")
            || s.contains("dns")
            || s.contains("name resolution")
            || s.contains("lookup ")
            || s.contains("offline") {
            return .networkUnreachable
        }

        // 8. The destination isn't answering.
        if s.contains("connection refused")
            || s.contains("connection reset")
            || s.contains("connection lost")
            || s.contains("connection closed")
            || s.contains("connection aborted")
            || s.contains("broken pipe")
            || s.contains("i/o timeout")
            || s.contains("tls handshake timeout")
            || s.contains("context deadline exceeded")
            || s.contains("unexpected eof")
            || s.contains("timed out")
            || s.contains("timeout")
            || containsHTTPStatus(s, "502")
            || containsHTTPStatus(s, "503")
            || containsHTTPStatus(s, "504")
            || s.contains("bad gateway")
            || s.contains("service unavailable")
            || s.contains("gateway timeout")
            || s.contains("server is unavailable")
            || s.contains("temporarily unavailable")
            // A stat that failed because the host is gone is an outage. A
            // stat the server answered with "Operation unsupported" is a
            // refusal from a server that answered everything else in the
            // same run (FORTRESS: 44 refusals, 147,063 successful checks),
            // and calling that "Destination offline" sent the owner to check
            // a NAS that was fine. It falls through to `.unknown`, which is
            // environmental and never interrupts; the run's explanation
            // says what it actually was (`statRefusedExplanation`).
            || (s.contains("stat failed") && !s.contains("operation unsupported")) {
            return .destinationOffline
        }

        // 9. Permission. Everything the OS can refuse is environmental —
        //    including refusals an OS upgrade newly invents. The owner is
        //    told about it through the status row and the streak, never by
        //    an interruption on the first run.
        if s.contains("operation not permitted")
            || s.contains("permission denied")
            || s.contains("access denied")
            || s.contains("not permitted")
            || s.contains("eperm")
            || s.contains("eacces")
            || containsHTTPStatus(s, "403")
            || s.contains("forbidden")
            || s.contains("sandbox")
            || s.contains("tcc")
            || s.contains("not authorized to access") {
            return .permissionDenied
        }

        // 10. A path that is simply gone. Only ACTIONABLE when it is a path
        //     the owner picked; a system path that vanished across an OS
        //     upgrade is the OS's business, not theirs.
        if s.contains("no such file or directory")
            || s.contains("enoent")
            || s.contains("directory not found")
            || s.contains("path not found")
            || s.contains("source directory not found")
            || containsHTTPStatus(s, "404")
            || s.contains("doesn't exist")
            || s.contains("does not exist") {
            if isSystemManagedPath(sourcePath) || mentionsSystemManagedPath(s) {
                return .permissionDenied
            }
            return .pathMissing
        }

        // 11. Runs that stopped without an outcome.
        if s.contains("job not found")
            || s.contains("context canceled")
            || s.contains("context cancelled")
            || s.contains("interrupted")
            || s.contains("terminated")
            || s.contains("app was suspended")
            || s.contains("went to sleep")
            || s.contains("server restarted") {
            return .interrupted
        }

        // Nothing matched. Environmental by design.
        return .unknown
    }

    /// Whether an error string carries an explicit throttling signal.
    ///
    /// True when `code` appears in `text` as a standalone number — not as a
    /// run of digits inside a larger one.
    ///
    /// Every numeric rule in this file used to be a bare `contains("504")`,
    /// and a byte count is a run of digits: `sizes differ … 3544571904` has
    /// a 504 in it and was classified DESTINATION OFFLINE for it; any size,
    /// request ID or offset containing 401 was read as a credentials failure
    /// and told the owner to sign in again — on an sftp remote with no
    /// sign-in. Standalone codes still match: "HTTP 504", "status: 401",
    /// "Error 403:". Digits glued to digits do not — and neither do digits
    /// glued to letters: an S3 RequestID like `18D429C21C63209F` has a 429
    /// in it bounded by hex letters, and a digit-only boundary let that
    /// through as a rate limit. The boundary is any alphanumeric.
    static func containsHTTPStatus(_ text: String, _ code: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: "(?<![0-9A-Za-z])\\Q\(code)\\E(?![0-9A-Za-z])") else {
            return text.contains(code)
        }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Shared with the in-transfer stall detector so "rate limited" means
    /// exactly one thing across the app.
    static func isRateLimited(_ lowercasedText: String) -> Bool {
        let s = lowercasedText
        return containsHTTPStatus(s, "429")
            || s.contains("too many requests")
            || s.contains("rate limit") || s.contains("rate-limit") || s.contains("ratelimit")
            || s.contains("rate_limited") || s.contains("rate limited")
            || s.contains("slow down") || s.contains("slowdown")
            || s.contains("throttl")
            || s.contains("userratelimitexceeded")
            || s.contains("request rate")
            || s.contains("backoff")
            || s.contains("try again later")
    }

    /// Paths whose contents the system owns. A failure under one of these
    /// is never the owner's to fix, so it must not be reported as an
    /// actionable missing folder — this is the specific guard that keeps an
    /// OS upgrade from generating a nag.
    private static let systemManagedPrefixes = [
        "/system", "/library", "/private/var", "/var", "/usr", "/bin",
        "/sbin", "/cores", "/dev", "/.vol",
        "/library/caches", "/library/containers", "/library/group containers",
        "/library/application support/com.apple",
        "/library/mobile documents",
        "/.timemachine", "/.mobilebackups"
    ]

    static func isSystemManagedPath(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        let p = path.lowercased()
        // A user's own ~/Library is just as system-managed for this
        // purpose: an OS upgrade re-protects containers inside it every
        // year, and nothing the owner does in Finder fixes that.
        if p.contains("/library/") { return true }
        return systemManagedPrefixes.contains { p.hasPrefix($0) }
    }

    private static func mentionsSystemManagedPath(_ lowercasedText: String) -> Bool {
        let s = lowercasedText
        return s.contains("/system/")
            || s.contains("/library/")
            || s.contains("/private/var")
            || s.contains("/.vol/")
            || s.contains("com.apple.")
    }

    private static func mentionsVolume(_ lowercasedText: String) -> Bool {
        lowercasedText.contains("/volumes/")
    }
}
