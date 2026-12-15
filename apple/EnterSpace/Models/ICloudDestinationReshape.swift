//
//  ICloudDestinationReshape.swift
//  Enter Space
//
//  Making a SEEDED iCloud destination collapsible, by moving the bytes that are
//  already there into the shape the unified job expects — and, far more often,
//  refusing to.
//
//  WHY THIS EXISTS
//  ---------------
//  `ICloudBackupMigration` explains the geometry in full; the short version is
//  that the old two-job era left every destination looking like
//
//      <dest>/…                     CloudDocs content
//      <dest>/Apps/<container>/…    app ubiquity containers
//
//  and a unified job rooted at `~/Library/Mobile Documents` wants
//
//      D/com~apple~CloudDocs/…      and      D/<container>/…
//
//  Solve for D and you get `D = parent(<dest>)` from the first equation and
//  `D = <dest>/Apps` from the second. They contradict, so no re-rooting of the
//  job alone can reconcile a seeded destination — which is exactly why the
//  migration refuses one. The owner of this app has FIVE such pairs and wants
//  them merged anyway, so the only remaining move is to change the DESTINATION
//  until the contradiction goes away:
//
//      1. mkdir <dest>/com~apple~CloudDocs
//      2. move every child of <dest> except `Apps` into it
//      3. move every child of <dest>/Apps up into <dest>
//      4. remove the now-empty <dest>/Apps
//
//  after which `D = <dest>` satisfies both equations and the existing collapse
//  can run untouched.
//
//  ORDERING IS A SAFETY PROPERTY, NOT A PREFERENCE
//  -----------------------------------------------
//  Step 2 MUST complete before step 3 begins. Run them the other way round and
//  a container promoted to `<dest>/Ari` is then swept into
//  `<dest>/com~apple~CloudDocs/Ari` by step 2 — app data filed as iCloud Drive
//  content, silently, with no error anywhere. `validateOrdering` states the
//  invariant and a test enforces it, because the emitted order is the only
//  thing standing between a correct reshape and a scrambled one.
//
//  Step 4 is the ONLY delete this file ever issues, and it is a directory
//  rmdir gated on that directory listing empty. Nothing else here deletes
//  anything: `rclone`'s move already removes the source as part of the move,
//  and every move is verified present at its target and absent at its source
//  before the next one starts.
//
//  THE OBSERVATION IS TWO DIRECTORY LEVELS, NOT A RECURSIVE WALK
//  --------------------------------------------------------------
//  Every operation this file emits is DIRECTORY-LEVEL: mkdir one folder, move
//  each child of `<dest>`, move each child of `<dest>/Apps`, rmdir `Apps`.
//  Nothing below those two levels is ever named, moved or decided about. So the
//  observation the planner needs is exactly two listings — the children of
//  `<dest>` and the children of `<dest>/Apps` — and not the recursive walk this
//  originally did.
//
//  The recursive walk was there for ONE thing: per-subtree byte and file totals,
//  so the plan could state what each move costs. On the machine that motivated
//  this feature that is five destinations, each holding hundreds of thousands of
//  files, and the walk cost minutes per destination before the first word of the
//  plan could be drawn. Cost reporting is worth having; it is not worth having
//  BEFORE the plan, and it is not worth having unconditionally.
//
//  So: the probe is shallow, and sizes are an explicit, streamed, per-destination
//  action the user asks for afterwards. What that costs in rigour is nothing —
//  work through the eighteen refusals and not one of them needs to see inside a
//  subtree:
//
//    • appsFolderMissing / appsIsNotADirectory / cloudDocsFolderAlreadyExists /
//      destinationEmpty — names and types at `<dest>`, i.e. listing one.
//    • appsFolderEmpty / cloudDocsContainerInsideApps /
//      versionStoreInsideAppsFolder — names and types DIRECTLY inside `Apps`,
//      i.e. listing two. (A loose FILE inside `Apps` used to be a refusal in
//      this group. It is not one any more — see step 7 of `plan`.)
//    • reservedNameAtDestination — a NAME present in both listings whose
//      sidecar is present in the first. Still two listings. `com~apple~CloudDocs` inside `Apps` is a child of
//      `Apps`, never deeper: a container nested further down is not a container
//      and is not promoted. A loose file inside `Apps` is likewise a direct
//      child; the one-level listing reports `isDir` from the backend for every
//      entry, which is STRICTER than the recursive walk was — that one inferred
//      directory-ness from a name having descendants, so an empty directory or
//      a backend that omits directory rows could be read as a file.
//    • nameCollision — the intersection of listing one and listing two. Both
//      sides are top-level names by construction, so it needs neither.
//    • journalContradictsTree — the same two name sets.
//    • listingIncomplete — see below.
//    • the backend, pair, sync-running and collapse refusals never touched the
//      tree at all.
//
//  `listingIncomplete` is the one that had to be re-derived rather than carried
//  over. It used to mean "the recursive walk was capped or hit an unreadable
//  subdirectory". It now means "one of the two directory listings did not come
//  back whole" — either it errored (which surfaces as `destinationUnreadable`)
//  or it came back exactly at the pagination cap, which is indistinguishable
//  from being truncated. A truncated top-level listing is the dangerous one: a
//  missing name is a child that never gets demoted and then reads back as a
//  promoted container, so it refuses rather than plans. Depth was never what
//  made that check load-bearing.
//
//  Sizes, being display-only, are allowed to be unknown — but never SILENTLY:
//  an unmeasured move says so in the plan text instead of printing "0 bytes",
//  and on a copy-then-delete backend, where the byte total IS the cost the user
//  is paying, the plan says in words that a per-byte charge applies and that
//  nobody has measured it.
//
//  It used to go further and REFUSE to be confirmed until a measurement had
//  run. That was wrong in the same way the reserved-name refusal below was
//  wrong: it turned a warning into a locked door, and the door was locked by
//  minutes of recursive listing that changes not one of the moves behind it.
//  The cost warning stays, the gate is gone, and measuring is offered.
//
//  WHY THE PLANNER IS PURE
//  -----------------------
//  Same reason as `ICloudBackupMigration`: the failure mode is silent data
//  loss at a destination nobody looks at until they need it. `plan` is a
//  function from an OBSERVED layout (plus an optional resume journal) to a list
//  of operations and a list of refusals. No rclone, no network, no UserDefaults.
//  The executor is a separate type that does nothing but feed it observations
//  and carry out what it returned, in the order it returned them.
//
//  RESUME IS RE-OBSERVATION
//  ------------------------
//  A crash mid-reshape leaves a destination in a state that is itself a
//  perfectly good input to `plan`: some children already under
//  `com~apple~CloudDocs`, `Apps` still present with some containers moved out.
//  Re-planning that observation naturally emits only the work that remains, so
//  idempotence is structural rather than bookkept — a completed reshape
//  observes as `alreadyReshaped` and yields zero operations. The journal exists
//  for ONE thing the observation cannot supply: whether an existing
//  `com~apple~CloudDocs` folder is ours (a resume) or the user's (a refusal).
//
//  VERSION HISTORY IS OUT OF SCOPE, DELIBERATELY — READ THIS BEFORE CHANGING IT
//  ---------------------------------------------------------------------------
//  Each sync of the pair has its own `--backup-dir` OUTSIDE the destination:
//
//      PCloud Syncs:iCloud Drive        → .previous-versions/iCloud Drive
//      PCloud Syncs:iCloud Drive/Apps   → .previous-versions/iCloud Drive-Apps
//
//  Snapshot contents are stored relative to each sync's own destination root,
//  so after the reshape the unified job's live paths gain a
//  `com~apple~CloudDocs/` prefix that the primary's historical snapshots do not
//  have. (The app-data half already matches: `<container>/…` either way.) The
//  obvious repair — reshape each dated snapshot the same way and merge the two
//  backup dirs — is NOT done here, and the reason is concrete:
//
//    `BackupCatalog.CatalogVersion.contentFs` is a FULLY-QUALIFIED rclone fs
//    computed at record time, precisely so restore never has to re-derive it.
//    Every pre-reshape versioned row already points at
//    `PCloud Syncs:.previous-versions/iCloud Drive/<date>/<path>`. Moving those
//    bytes turns every one of those pointers into a dangling reference, and the
//    only code that could rewrite them lives in BackupCatalog / RestoreService /
//    PointInTimeResolver. So reshaping history would convert "history recorded
//    under a stale prefix, bytes intact and exactly where the catalog says they
//    are" into "history recorded under a stale prefix AND bytes gone from where
//    every pointer says they are". Strictly worse, for a cosmetic gain.
//
//  Multiply that by the size of the problem — one dated directory per run per
//  sync across the whole retention window, versus one move per top-level child
//  of the live tree — and the history reshape is both the riskiest and the
//  least verifiable part of the job while being the only part that cannot be
//  made correct. So:
//
//    THE RESHAPE TOUCHES THE LIVE DESTINATION TREE ONLY. Backup dirs are not
//    moved, not merged, not renamed, not deleted. Every historical byte stays
//    at the exact fs its catalog row names, and stays restorable from it.
//
//  What the user loses, stated in `historyConsequence` and rendered verbatim in
//  the confirmation UI before anything moves: once the unified job records its
//  first run, Time Portal's SYNC-SCOPED browsing of pre-reshape CloudDocS
//  versions stops resolving, because that sync's tree-relative paths have
//  gained a `com~apple~CloudDocs/` prefix and the catalog is keyed on the
//  path. The bytes are still there and still fetchable by path; the index
//  entry for them no longer lines up. The app-data half is unaffected. New
//  history accrues correctly from the first unified run onward.
//

import Foundation

enum ICloudDestinationReshape {

    // MARK: - Observation (the pure planner's input)

    /// One entry of a recursive listing of `<dest>`, path relative to `<dest>`.
    ///
    /// Deliberately a flat list rather than a tree: it is exactly what
    /// `DirectRcloneInterface.listBackupContentsChecked` returns, so the
    /// executor does no shaping the planner cannot see and the tests can hand
    /// in literal fixtures.
    struct RemoteEntry: Equatable, Hashable {
        var path: String
        var isDirectory: Bool
        var size: Int64

        init(path: String, isDirectory: Bool, size: Int64 = 0) {
            self.path = path
            self.isDirectory = isDirectory
            self.size = size
        }
    }

    /// One entry of a ONE-LEVEL listing, exactly as
    /// `DirectRcloneInterface.listFiles` reports it.
    ///
    /// This is the probe's real input now. `RemoteEntry` above survives for the
    /// deep path — the opt-in size measurement, and the fixtures that describe a
    /// whole tree in one literal — but nothing the planner DECIDES comes from it
    /// any more.
    struct DirectoryEntry: Equatable, Hashable {
        var name: String
        var isDirectory: Bool
        /// Byte size of a FILE. Meaningless on a directory row — rclone reports
        /// 0 or -1 there, never a subtree total — so it is read only for files.
        var size: Int64

        init(name: String, isDirectory: Bool, size: Int64 = 0) {
            self.name = name
            self.isDirectory = isDirectory
            self.size = size
        }
    }

    /// A top-level name at `<dest>` (or inside `<dest>/Apps`).
    ///
    /// `byteCount`/`fileCount` are subtree totals and are only meaningful when
    /// `sizeKnown` is true. A shallow observation knows them for a FILE child
    /// (one file, its own size) and cannot know them for a DIRECTORY child
    /// without walking it, so it says so rather than reporting zero — a zero
    /// here would render as "0 files, Zero KB" and read as a free move.
    struct Child: Equatable, Hashable {
        var name: String
        var isDirectory: Bool
        var byteCount: Int64
        var fileCount: Int
        var sizeKnown: Bool = true
    }

    /// How a backend implements "move", which decides whether this reshape is
    /// free, expensive, or refused outright.
    enum MoveCapability: Equatable {
        /// Native rename: `DirMove`/`Move` on the backend. A whole subtree moves
        /// with one API call and zero bytes transferred anywhere.
        case serverSideRename
        /// No rename, but a server-side COPY exists, so rclone copies within the
        /// provider and then deletes the source. Bytes never touch this Mac, but
        /// it is not free: it is a full re-write of the data at the provider,
        /// billed and rate-limited accordingly. Stated in the plan, never
        /// incurred silently.
        case serverSideCopyThenDelete
        /// rclone would have to stream every byte down to this Mac and back up.
        /// For ~29 GB across five destinations that is not a move, it is a
        /// restore followed by a re-upload. Refused.
        case streamsThroughThisMac
        /// A backend we have no opinion about. Refused — guessing here is
        /// guessing with the user's only offsite copy.
        case unknown
    }

    /// Everything the planner is allowed to know about one destination.
    struct DestinationLayout: Equatable {
        /// rclone remote name, no colon. nil for a local destination.
        var remote: String?
        /// Remote-relative destination path of the PRIMARY sync, e.g.
        /// `iCloud Drive` or `Backup/iCloud Drive`. No leading/trailing slash.
        var destinationPath: String
        /// Terminal backend type after unwrapping crypt/alias/chunker/compress.
        var backendType: String
        var capability: MoveCapability
        /// One level of `<dest>`.
        var rootChildren: [Child]
        /// One level of `<dest>/Apps`. nil when `Apps` does not exist at all.
        var appsChildren: [Child]?
        /// Names directly inside `com~apple~CloudDocs`, when it exists and
        /// could be listed. Nil means "not looked at" and must never be read
        /// as "empty" — the difference decides whether an interrupted repair
        /// is a stale record or two real copies.
        var cloudDocsChildNames: Set<String>?
        /// False when `Apps` exists but is a FILE.
        var appsIsDirectory: Bool
        /// False when the recursive listing was capped or hit an unreadable
        /// subdirectory. A partial observation cannot support a plan.
        var listingComplete: Bool

        /// `"PCloud Syncs:iCloud Drive"` — the key everything else is filed
        /// under, including the journal and the migration's allow-list.
        var key: String { ICloudDestinationReshape.destinationKey(remote: remote, path: destinationPath) }
    }

    // MARK: - Refusals

    /// Why a destination was not reshaped. Every case names something we could
    /// not PROVE, never a fault of the user's setup — and every case leaves the
    /// destination byte-for-byte as it was found.
    enum Refusal: Equatable, Hashable {
        /// `<dest>` has no `Apps` child, so there is no app-data tree to promote
        /// and the destination is not the two-job shape we know how to reshape.
        case appsFolderMissing
        /// Something named `Apps` is there, but it is a file.
        case appsIsNotADirectory
        /// A `com~apple~CloudDocs` folder is already at `<dest>` and no journal
        /// of ours claims it. It may be a previous hand-made attempt, or real
        /// user data — either way its contents are not ours to merge into.
        case cloudDocsFolderAlreadyExists
        /// A name inside `Apps/` is also a name at `<dest>`. Promoting it would
        /// land on top of a CloudDocs child, and a half-finished resume could
        /// land them on each other in either direction.
        case nameCollision(names: [String])
        /// A container inside `Apps/` is itself called `com~apple~CloudDocs`.
        case cloudDocsContainerInsideApps
        /// A reserved folder exists BOTH at `<dest>` and inside `Apps`, and the
        /// sidecar name the inner one would be promoted to is occupied too. Two
        /// folders that both hold data, one name each, and no free name to
        /// separate them into — so nothing is overwritten and nothing is moved.
        ///
        /// Narrowed from its original meaning. It used to fire on the mere
        /// PRESENCE of a reserved name at `<dest>`, which refused the whole
        /// destination over Enter Space's own manifest folder; those names are
        /// now left exactly where they are. See the reserved-names section
        /// above for the full reasoning.
        case reservedNameAtDestination(names: [String])
        /// A version store inside `Apps`. Promoting it would MOVE a backup dir,
        /// which is the one thing this file's invariant forbids: every
        /// `BackupCatalog.CatalogVersion.contentFs` is a fully-qualified
        /// pointer at those bytes and nothing here could rewrite them.
        case versionStoreInsideAppsFolder(names: [String])
        /// `Apps` exists but holds nothing, and no journal says we already
        /// promoted its contents. An empty companion destination contradicts
        /// "this pair is seeded", so we do not know what we are looking at.
        case appsFolderEmpty
        /// `<dest>` holds nothing at all. Nothing to reshape; and an unseeded
        /// pair is one `ICloudBackupMigration` already collapses for free.
        case destinationEmpty
        /// The recursive listing was capped or incomplete, so the plan could
        /// neither be complete nor state honest totals.
        case listingIncomplete
        /// The backend cannot move without streaming every byte through this
        /// Mac.
        case backendCannotMoveServerSide(type: String)
        /// A backend we have no move-capability opinion about.
        case backendUnrecognized(type: String)
        /// A journal exists for this destination but the tree does not match
        /// what it recorded — an operation it marked done has a source that is
        /// still present. Two copies may exist and we will not choose between
        /// them.
        case journalContradictsTree(details: [String])
        /// The app LOOKED and found the same names at the top level and inside
        /// com~apple~CloudDocs. Distinct from the case above because the advice
        /// is opposite: there is nothing to re-plan and nothing to look up —
        /// there are two copies and one of them has to go.
        case duplicatesAfterInterruptedRepair(names: [String])
        /// One (or both) syncs of the pair is running right now. A sync racing a
        /// reshape would re-upload into the shape it is being moved out of.
        case syncIsRunning(names: [String])
        /// No `<primary, companion>` pair was found for this destination, so
        /// there is nothing whose geometry the reshape would be fixing.
        case pairNotFound
        /// The reshape would succeed but the collapse that gives it a point
        /// would not, so we would strand the destination in the unified shape
        /// with two jobs still writing the old one. Never start.
        case collapseWouldNotFollow(reason: String)
        /// A destination on the local filesystem rather than an rclone remote.
        /// The recursive-listing and move calls this uses are addressed as
        /// `remote:path`; there is no remote to name, and inventing one would
        /// be guessing at which fs the paths belong to.
        case localDestinationNotSupported
        /// rclone could not list the destination at all.
        case destinationUnreadable(message: String)

        /// One sentence, written for a human reading a plan or a support reply.
        var explanation: String {
            switch self {
            case .appsFolderMissing:
                return "There is no ‘Apps’ folder at this destination, so it isn’t the two-job layout this reshape knows how to fix. Nothing was changed."
            case .appsIsNotADirectory:
                return "‘Apps’ at this destination is a file, not a folder. Nothing was changed."
            case .cloudDocsFolderAlreadyExists:
                return "A ‘com~apple~CloudDocs’ folder already exists at this destination and Enter Space didn’t create it. Its contents aren’t ours to merge into, so nothing was changed."
            case .nameCollision(let names):
                return "These names exist both inside ‘Apps’ and at the top of the destination: \(names.joined(separator: ", ")). Moving one onto the other could lose data, so nothing was changed."
            case .cloudDocsContainerInsideApps:
                return "There is a folder called ‘com~apple~CloudDocs’ inside ‘Apps’. That collides with the folder the reshape creates, so nothing was changed."
            case .reservedNameAtDestination(let names):
                return "These Enter Space folders exist both at the top of the destination and inside ‘\(appsFolderName)’, and the name each inner one would be moved aside to is taken as well: \(names.joined(separator: ", ")). Separating them would mean writing one over the other, so nothing was changed."
            case .versionStoreInsideAppsFolder(let names):
                return "‘\(appsFolderName)’ contains previous-version storage: \(names.joined(separator: ", ")). Every recorded version points at the exact location its files are stored in, so moving that folder would break every one of those records. Nothing was changed."
            case .appsFolderEmpty:
                return "‘Apps’ is empty. A seeded app-data backup shouldn’t be, so we can’t tell what this destination is. Nothing was changed."
            case .destinationEmpty:
                return "This destination is empty, so there is nothing to reshape — and an empty destination can already be merged without moving anything."
            case .listingIncomplete:
                return "The destination couldn’t be listed all the way through, so the plan would be incomplete and its totals would be wrong. Nothing was changed."
            case .backendCannotMoveServerSide(let type):
                return "The ‘\(type)’ backend can’t move files without downloading and re-uploading every byte through this Mac. That isn’t a move, so this destination is refused."
            case .backendUnrecognized(let type):
                // An EMPTY type is a different failure from an unfamiliar one:
                // it means this app could not read what the backend IS, not
                // that the backend is unknown to it. Saying "the ‘’ backend"
                // blamed the storage for a gap on our side.
                guard !type.isEmpty else {
                    return "Enter Space couldn’t determine what kind of storage this destination uses, so it can’t tell whether a move here would be a real server-side move or a full download and re-upload, and it won’t guess with your only offsite copy. This normally means the rclone server did not answer — it is asked directly for the remote's type. Check again, and if it persists the remote may need re-authorising."
                }
                return "Enter Space doesn’t know whether the ‘\(type)’ backend can move files without re-uploading them, and won’t guess with your only offsite copy. This destination is refused."
            case .duplicatesAfterInterruptedRepair(let names):
                // The app has already looked. Telling the user to go and look
                // would be worse than useless here — it is the advice for the
                // OTHER case, and printing it after "two copies" is the app
                // contradicting itself in the same paragraph.
                return "An earlier repair here was interrupted after copying but before removing the originals, so these exist in TWO places at this destination — once at the top level and once inside ‘\(cloudDocsFolderName)’: \(names.joined(separator: ", ")). "
                    + "Nothing was changed and nothing is lost; both copies are intact. "
                    + "Enter Space will not choose between two copies of your only offsite backup, so this needs one decision from you: for each name, keep the copy inside ‘\(cloudDocsFolderName)’ (that is where the repair is moving everything) and delete the one at the top level — after checking they match, if the name is one you care about. "
                    + "‘.DS_Store’ and ‘Desktop.rclonelink’ are a Finder view file and a symlink placeholder, so the top-level ones can simply go. Once the top level is clear of these, check again and the repair continues."
            case .journalContradictsTree(let details):
                // WHAT THIS ACTUALLY MEANS, AND WHAT TO DO ABOUT IT.
                //
                // The old wording said the tree "no longer matches what it
                // recorded" and stopped there, which tells the user something
                // is wrong and nothing about which thing or what to do. There
                // are exactly two possibilities and they need opposite
                // responses, so the message now names both and says how to
                // tell them apart.
                //
                // Enter Space cannot tell them apart itself: the dry run reads
                // the top level and ‘Apps’, never inside com~apple~CloudDocs,
                // so it does not know whether a second copy is in there. It
                // refuses rather than guess, and that is the right call with
                // one offsite copy — but the user can answer it in about a
                // minute, so it should say how.
                return "A previous reshape of this destination was interrupted, and these items are recorded as already moved but are still where they started: "
                    + "\(details.joined(separator: "; ")). "
                    + "Nothing was changed. There are two ways this happens and they need different answers. "
                    + "MOST LIKELY the move never actually finished and the record is simply stale — look inside ‘\(cloudDocsFolderName)’ at this destination, and if these names are NOT in there, that is the case: delete this destination's interrupted-repair record (Details ▸ has the path) and check again, and the repair will re-plan the moves properly. "
                    + "THE OTHER CASE is that the same name is in BOTH places, which means two copies exist — compare them and remove the one you do not want to keep before repairing. Enter Space will not choose between two copies of your only offsite backup."
            case .syncIsRunning(let names):
                return "\(names.joined(separator: " and ")) \(names.count == 1 ? "is" : "are") running right now. A backup writing while the destination is being reshaped would undo the reshape, so nothing was started."
            case .pairNotFound:
                return "No ‘iCloud Drive’ + ‘… (App Data)’ pair points at this destination, so there is no split to undo."
            case .collapseWouldNotFollow(let reason):
                return "The reshape would work but the merge that gives it a point would not: \(reason) Starting would leave the destination in the new shape with two jobs still writing the old one, so nothing was started."
            case .localDestinationNotSupported:
                return "This backup goes to a folder on this Mac rather than to a remote. Reshaping local destinations isn’t supported here, so nothing was changed."
            case .destinationUnreadable(let message):
                return "The destination couldn’t be read: \(message) Nothing was changed."
            }
        }
    }

    // MARK: - Operations

    /// One unit of work. Small enough to verify individually, big enough that a
    /// whole subtree moves in one backend call where the backend supports it.
    struct Operation: Equatable, Hashable, Identifiable {
        enum Kind: String, Equatable, Hashable {
            /// `mkdir <dest>/com~apple~CloudDocs`.
            case createCloudDocsFolder
            /// A leftover from an interrupted repair, parked rather than
            /// deleted: `<dest>/<name>` → `<dest>/.enterspace/…/<name>`,
            /// while the copy inside com~apple~CloudDocs stays put.
            case setAsideDuplicate
            /// A file the operating system scattered inside `Apps` (`.DS_Store`
            /// and its kin), parked rather than deleted:
            /// `<dest>/Apps/<name>` → `<dest>/.enterspace/…/<name>`. It is not
            /// backup content and no sync would ever upload it again, but
            /// `Apps` cannot be removed while it is in there.
            case setAsideSystemFile
            /// `<dest>/<name>` → `<dest>/com~apple~CloudDocs/<name>`.
            case demote
            /// `<dest>/Apps/<name>` → `<dest>/<name>`.
            case promote
            /// `rmdir <dest>/Apps`, gated on it listing empty.
            case removeAppsFolder
        }

        /// Stable across re-plans of the same destination — this is the journal
        /// key, so it must not encode anything that changes between runs
        /// (sizes, dates, ordering).
        var id: String
        var kind: Kind
        /// Remote-relative source path.
        var sourcePath: String
        /// Remote-relative target path. nil for the two structural operations.
        var targetPath: String?
        var isDirectory: Bool
        var byteCount: Int64
        var fileCount: Int
        /// False when nobody has walked this subtree yet, so `byteCount` and
        /// `fileCount` are placeholders rather than measurements. Deliberately
        /// NOT part of `makeID` — measuring a subtree must not change the
        /// journal key of the move that carries it.
        var sizeKnown: Bool = true

        static func makeID(kind: Kind, name: String) -> String {
            switch kind {
            case .createCloudDocsFolder: return "mkdir:com~apple~CloudDocs"
            case .removeAppsFolder: return "rmdir:Apps"
            case .setAsideDuplicate: return "setaside:\(name)"
            case .setAsideSystemFile: return "systemfile:\(name)"
            case .demote: return "demote:\(name)"
            case .promote: return "promote:\(name)"
            }
        }

        /// One line for the rendered plan, in the user's terms.
        ///
        /// An unmeasured move says "size not measured" rather than printing the
        /// placeholder zero. The move itself is identical either way — what is
        /// unknown is what it CONTAINS, not what it does.
        func describe(capability: MoveCapability) -> String {
            let size: String
            if sizeKnown {
                let cost = capability == .serverSideCopyThenDelete && byteCount > 0
                    ? " (\(ICloudDestinationReshape.formatBytes(byteCount)) re-written at the provider)"
                    : ""
                size = "\(fileCount) file\(fileCount == 1 ? "" : "s"), \(ICloudDestinationReshape.formatBytes(byteCount))\(cost)"
            } else {
                size = capability == .serverSideCopyThenDelete
                    ? "size not measured, so the bytes re-written at the provider are not known"
                    : "size not measured"
            }
            switch kind {
            case .createCloudDocsFolder:
                return "Create the folder \(targetPath ?? sourcePath)"
            case .setAsideDuplicate:
                return "Set aside the leftover copy \(sourcePath) → \(targetPath ?? "") (nothing is deleted; the copy inside com~apple~CloudDocs is kept)"
            case .setAsideSystemFile:
                return "Set aside the system file \(sourcePath) → \(targetPath ?? "") (not backup content; nothing is deleted)"
            case .demote:
                return "Move \(sourcePath) → \(targetPath ?? "") — \(size)"
            case .promote:
                let aside = isRenamedAside
                    ? " (renamed so it can’t write over the folder of the same name already there)"
                    : ""
                return "Move \(sourcePath) → \(targetPath ?? "")\(aside) — \(size)"
            case .removeAppsFolder:
                return "Remove the empty folder \(sourcePath)"
            }
        }

        /// True when this promotion lands under a different NAME than it had —
        /// the sidecar that keeps two same-named reserved folders apart. Derived
        /// rather than stored so it can never disagree with the paths.
        var isRenamedAside: Bool {
            guard kind == .promote, let targetPath else { return false }
            return ICloudDestinationReshape.lastComponent(of: targetPath)
                != ICloudDestinationReshape.lastComponent(of: sourcePath)
        }

        /// Four or five words for the progress bar's "what is happening now"
        /// line. Not a substitute for `describe` — that is the audit trail; this
        /// is what somebody watching a bar needs to read at a glance.
        var stepDescription: String {
            let name = ICloudDestinationReshape.lastComponent(of: sourcePath)
            switch kind {
            case .createCloudDocsFolder:
                return "Creating the iCloud Drive folder"
            case .setAsideDuplicate:
                return "Setting aside the leftover ‘\(name)’"
            case .setAsideSystemFile:
                return "Setting aside the system file ‘\(name)’"
            case .demote:
                return "Filing ‘\(name)’ under iCloud Drive"
            case .promote:
                return isRenamedAside
                    ? "Moving ‘\(name)’ aside"
                    : "Moving app data ‘\(name)’ up"
            case .removeAppsFolder:
                return "Removing the empty ‘\(name)’ folder"
            }
        }
    }

    // MARK: - Journal

    /// Durable record of an in-flight reshape.
    ///
    /// It exists for exactly one question the tree cannot answer: is the
    /// `com~apple~CloudDocs` folder sitting at `<dest>` ours, or the user's?
    /// Everything else about resuming is derived by re-observing the tree,
    /// which is the only account of it that cannot go stale.
    struct Journal: Codable, Equatable, Hashable {
        var destinationKey: String
        /// Set the moment `createCloudDocsFolder` succeeds. Until then an
        /// existing folder of that name is somebody else's.
        var createdCloudDocsFolder: Bool = false
        /// Written BEFORE the first promotion runs, never after — and that
        /// ordering is the whole point of the field.
        ///
        /// Once containers start being promoted, a container sitting at
        /// `<dest>` is indistinguishable by NAME from a CloudDocs child that
        /// has not been demoted yet. A resume that could not tell them apart
        /// would demote the promoted container straight back into
        /// `com~apple~CloudDocs` — app data silently refiled as iCloud Drive
        /// content, with no error anywhere. Recording completion of the demote
        /// phase before any promotion starts makes the answer structural: if
        /// this is set, nothing at `<dest>` is a demote candidate, full stop,
        /// and that holds even if the crash lost the journal write for an
        /// individual promotion.
        var demotePhaseCompletedAt: Date?
        /// Operation ids completed AND verified, in the order they finished.
        var completedOperationIDs: [String] = []
        var startedAt: Date = Date()
        var updatedAt: Date = Date()
        var finishedAt: Date?
        var lastError: String?

        var isFinished: Bool { finishedAt != nil }
        var demotePhaseIsComplete: Bool { demotePhaseCompletedAt != nil }

        mutating func markCompleted(_ operation: Operation, at date: Date = Date()) {
            if operation.kind == .createCloudDocsFolder { createdCloudDocsFolder = true }
            if !completedOperationIDs.contains(operation.id) {
                completedOperationIDs.append(operation.id)
            }
            updatedAt = date
        }
    }

    // MARK: - Plan

    struct Plan: Equatable {
        var destinationKey: String
        var remote: String?
        var destinationPath: String
        var backendType: String
        var capability: MoveCapability
        var operations: [Operation] = []
        var refusals: [Refusal] = []
        /// Things worth telling the user that are not refusals — chiefly a
        /// stale interrupted-repair record that was resolved rather than
        /// blocking the destination.
        var notes: [String] = []
        /// True when the destination already has the unified geometry — the
        /// no-op case, and what a second run of a completed reshape produces.
        var alreadyReshaped: Bool = false
        /// True when a journal for this destination was found and used.
        var resumed: Bool = false
        /// Operations a journal already recorded as done, so the UI can say
        /// "picking up where it stopped" instead of "starting over".
        var alreadyDoneCount: Int = 0
        /// Reserved names at `<dest>` this plan deliberately does not touch —
        /// Enter Space's own folders and any version store. Carried on the plan
        /// so the rendered text can SAY they were left alone; a folder that is
        /// silently skipped reads as a folder that was overlooked.
        var leftInPlace: [String] = []

        /// Refusals mean nothing will run. Operations mean something will.
        var willRun: Bool { refusals.isEmpty && !operations.isEmpty }
        var isNoOp: Bool { operations.isEmpty }

        /// Bytes/files MEASURED so far. When `sizesAreMeasured` is false these
        /// are a floor, not a total, and every place that shows them says so.
        var totalBytes: Int64 { operations.reduce(0) { $0 + $1.byteCount } }
        var totalFiles: Int { operations.reduce(0) { $0 + $1.fileCount } }
        var moveCount: Int { operations.filter { $0.kind == .demote || $0.kind == .promote }.count }

        /// True when every operation carries a real subtree measurement.
        var sizesAreMeasured: Bool { operations.allSatisfy(\.sizeKnown) }
        /// Moves whose contents nobody has walked yet.
        var unmeasuredMoveCount: Int { operations.filter { !$0.sizeKnown }.count }

        /// The plan states a cost the user is being asked to pay, but nobody
        /// has measured it. Only ever true on a copy-then-delete backend, where
        /// the byte total IS the cost; on a rename backend the sizes are
        /// description, not price, and a move of unknown size is still free.
        var costIsUnmeasured: Bool {
            capability == .serverSideCopyThenDelete && !sizesAreMeasured && moveCount > 0
        }

        var destinationDescription: String { destinationKey }

        /// A fingerprint of exactly what the user is being asked to approve.
        /// The executor refuses to run a plan whose fingerprint the user did
        /// not confirm, so a plan that changed between rendering and pressing
        /// the button cannot be executed by accident.
        ///
        /// The size STATE is part of it, and deliberately so: "five moves,
        /// sizes unknown" and "five moves, 29 GB re-written at the provider"
        /// are different things to agree to even though they are the same
        /// moves. Measuring after ticking therefore un-ticks, and the user
        /// re-approves having read the number.
        var fingerprint: String {
            var parts = [destinationKey, backendType, alreadyReshaped ? "done" : "todo"]
            // What the plan leaves alone is part of what was agreed to: a
            // destination that gained one of Enter Space's own folders between
            // being read and being repaired is a different destination.
            parts.append("left:\(leftInPlace.joined(separator: ","))")
            parts.append(contentsOf: operations.map { "\($0.id)>\($0.targetPath ?? "-")" })
            parts.append(contentsOf: refusals.map { "!\($0)" })
            parts.append(sizesAreMeasured ? "sized:\(totalBytes)/\(totalFiles)" : "sized:unmeasured")
            return ICloudDestinationReshape.digest(parts.joined(separator: "|"))
        }
    }

    // MARK: - Constants

    /// The one container that is "iCloud Drive" in Finder, and the folder every
    /// demoted child lands in.
    static let cloudDocsFolderName = ICloudDriveBackupTemplate.cloudDocsContainerName

    /// Where this app keeps its own things at a destination.
    static let reservedHoldingFolder = ".enterspace"
    /// Inside it, where leftovers from an interrupted repair are parked. Dated
    /// so a second interruption cannot land on the first one's holdings.
    static let interruptedRepairFolderName = "interrupted-repair-leftovers"
    /// Inside it, where operating-system files found loose in `Apps` are
    /// parked so the folder can be removed.
    static let systemFilesFolderName = "system-files-from-Apps"

    /// Files the operating system writes into any folder it is shown, and that
    /// are not anybody's data: Finder's view state, AppleDouble forks, the
    /// localisation marker, a custom-icon file, and the Windows equivalents.
    ///
    /// The same set `BackupVerification` and the File Provider already treat as
    /// noise. Every backup template excludes them, so none of these would be
    /// uploaded again — one found at a destination is a leftover from before
    /// that exclusion, and it must never be what stops a repair.
    static func isSystemFile(_ name: String) -> Bool {
        switch name {
        case ".DS_Store", ".localized", "Icon\r", "Thumbs.db", "desktop.ini":
            return true
        default:
            return name.hasPrefix("._")
        }
    }



    /// The invented level the legacy companion writes into.
    static let appsFolderName = "Apps"

    // MARK: Reserved names — what each one IS, not merely that it is special
    //
    //  WE WERE BLOCKING OUR OWN REPAIR WITH OUR OWN FOLDER
    //  ---------------------------------------------------
    //  `iCloud - Offsite` refused with "the destination holds folders that
    //  aren't iCloud Drive content and must not be moved into it: .enterspace".
    //  `.enterspace` is OURS. `BackupRunRecorder` writes a copy of every run's
    //  manifest to `<dest>/.enterspace/manifests/<syncID>/` on purpose, so a
    //  fresh Mac can rebuild the catalog from the destination alone. Refusing a
    //  destination because we put our own bookkeeping in it made the repair
    //  unavailable on exactly the destinations that had been backed up the
    //  longest.
    //
    //  The refusal was RIGHT that `.enterspace` is not iCloud Drive content and
    //  must not be demoted into `com~apple~CloudDocs`. It was wrong that the
    //  only way to honour that is to refuse the whole destination. `<dest>` is
    //  the destination root before the reshape and it is still the destination
    //  root after it — so a folder that belongs at the destination root is
    //  ALREADY where the unified layout wants it. The correct disposition is
    //  neither "demote" nor "refuse" but LEAVE IT EXACTLY WHERE IT IS.
    //
    //  So a reserved name now carries a ROLE, and the role decides:
    //
    //    • `.appOwned` — Enter Space's own folders at a destination root:
    //      `.enterspace*` (manifests, remote index cache) and
    //      `__external_symlink_targets__*` (follow-once symlink target copies,
    //      indexed LOCALLY by a path relative to the destination root). Both
    //      are correct exactly where they are. Left in place; never demoted,
    //      never deleted, never overwritten.
    //
    //    • `.versionStore` — `.previous-versions*`, `.rclone-versions*`. Left
    //      in place at `<dest>` for the same reason, and additionally NEVER
    //      MOVED FROM ANYWHERE, which is the invariant stated in the file
    //      header: every `BackupCatalog.CatalogVersion.contentFs` is a
    //      fully-qualified pointer at these bytes, and moving them turns every
    //      one of those pointers into a dangling reference with no code
    //      anywhere that could rewrite them. A version store found INSIDE
    //      `Apps` therefore still refuses — promoting it would be precisely the
    //      move the invariant forbids. See `versionStoreInsideAppsFolder`.
    //
    //  THE `Apps` SIDE, AND WHY A SIDECAR NAME RATHER THAN A MERGE
    //  -----------------------------------------------------------
    //  The companion sync's destination is `<dest>/Apps`, so the recorder
    //  writes ITS manifests to `<dest>/Apps/.enterspace/…`. The promotion phase
    //  moves every child of `Apps` up to `<dest>`, which for that one child
    //  means `Apps/.enterspace → <dest>/.enterspace`. When `<dest>/.enterspace`
    //  does not exist that is exactly right and it is a plain promotion.
    //
    //  When BOTH exist — the ordinary case for a pair that has been running for
    //  years — a plain promotion is a rename of one directory onto another.
    //  `DirectRcloneInterface.moveServerSide` is `renameFile`, and what a
    //  rename onto an existing directory does is a per-backend answer we do not
    //  have: merge, nest, or fail. Guessing costs the user a manifest tree. The
    //  alternative, merging them ourselves, means naming paths three and four
    //  levels down — the depth this planner deliberately does not observe — and
    //  still cannot be done atomically.
    //
    //  So the inner one is promoted to a SIDECAR name at `<dest>`:
    //
    //      <dest>/Apps/.enterspace  →  <dest>/.enterspace-from-Apps
    //
    //  One rename, nothing overwritten, both syncs' manifests intact and both
    //  still at the destination root. The sidecar matches the same reserved
    //  prefix, so every later plan leaves it alone forever. And the surviving
    //  sync keeps reading `<dest>/.enterspace/manifests/<its own id>/`, which
    //  is untouched — the companion is retired by the collapse, so nothing
    //  reads its manifests by path again; the bytes are kept because losing a
    //  record of what was backed up is not ours to do.
    //
    //  If BOTH the shared name and its sidecar are already taken, that is the
    //  one case left where two folders cannot be separated without overwriting
    //  one, and `reservedNameAtDestination` still refuses — narrowed to exactly
    //  that, and naming both paths.

    /// What a reserved name at a destination root actually is.
    enum ReservedRole: Equatable {
        /// Ordinary CloudDocs content. Demoted, and that is correct.
        case content
        /// Enter Space's own folder at a destination root. Left in place.
        case appOwned
        /// A version store. Left in place, and never moved from anywhere.
        case versionStore
    }

    /// Prefixes of Enter Space's own folders at a destination root. Matched by
    /// prefix because both are namespaced in the field: `.enterspace` holds the
    /// manifests AND the remote index cache, and the follow-once root is
    /// per-sync configurable (`ScheduledSync.externalSymlinkTargetsRoot`).
    static let appOwnedDestinationChildPrefixes: [String] = [
        ".enterspace",
        "__external_symlink_targets__",
    ]

    /// Prefixes of version stores. Matched loosely because the store is
    /// namespaced per destination (".previous-versions/iCloud Drive",
    /// ".previous-versions-iCloud Drive", …).
    static let versionStoreDestinationChildPrefixes: [String] = [
        ".previous-versions",
        ".rclone-versions",
    ]

    /// Names at `<dest>` that are NOT CloudDocs content and must never be
    /// demoted into `com~apple~CloudDocs`.
    ///
    /// Everything else at `<dest>` genuinely is CloudDocs content by
    /// construction, including loose files at the root of iCloud Drive — those
    /// are demoted, and that is correct.
    static let reservedDestinationChildren: Set<String> = [
        ".previous-versions",
        ".enterspace",
        "__external_symlink_targets__",
        ".rclone-versions",
    ]

    /// Every reserved prefix, whatever its role.
    static var reservedDestinationChildPrefixes: [String] {
        appOwnedDestinationChildPrefixes + versionStoreDestinationChildPrefixes
    }

    static func reservedRole(_ name: String) -> ReservedRole {
        if versionStoreDestinationChildPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .versionStore
        }
        if appOwnedDestinationChildPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .appOwned
        }
        return .content
    }

    /// Where a reserved folder inside `Apps` lands when a folder of the same
    /// name is already at `<dest>`. Deliberately still matches its own reserved
    /// prefix, so every subsequent plan leaves it in place rather than
    /// discovering it as new content.
    static func sidecarName(for name: String) -> String {
        "\(name)-from-\(appsFolderName)"
    }

    // MARK: - Backend capability

    /// Backends whose rclone driver implements BOTH `Move` and `DirMove`, so a
    /// whole subtree relocates with one API call and no bytes move anywhere.
    ///
    /// Conservative on purpose: a backend absent from both lists is REFUSED,
    /// not assumed. Adding one here is a claim that a directory rename is a
    /// metadata operation on that provider, and the cost of being wrong is a
    /// silent 29 GB round trip through a laptop.
    static let serverSideRenameBackends: Set<String> = [
        "local", "pcloud", "drive", "dropbox", "onedrive", "box", "sftp", "ftp",
        "mega", "jottacloud", "koofr", "opendrive", "premiumizeme", "putio",
        "seafile", "sharefile", "webdav", "yandex", "hidrive", "smb", "sia",
        "filefabric", "zoho", "nextcloud", "protondrive", "linkbox", "quatrix",
        "uptobox", "internetarchive", "netstorage", "storj", "iclouddrive",
    ]

    /// Backends with no rename but a real server-side COPY: rclone copies
    /// within the provider and deletes the source. Bytes stay off this Mac, but
    /// the data is fully re-written at the provider — API calls, possible
    /// early-delete and storage-class charges, and time proportional to size.
    /// Allowed, but the plan says so in bytes before anything runs.
    static let serverSideCopyBackends: Set<String> = [
        "s3", "b2", "swift", "azureblob", "gcs", "google cloud storage",
        "oos", "qingstor", "cos",
    ]

    /// Backends that would stream every byte through this Mac.
    static let streamingOnlyBackends: Set<String> = [
        "http", "memory", "union", "combine", "cache", "hasher",
    ]

    static func capability(forBackendType rawType: String) -> MoveCapability {
        let type = rawType.trimmingCharacters(in: .whitespaces).lowercased()
        if type.isEmpty { return .unknown }
        if serverSideRenameBackends.contains(type) { return .serverSideRename }
        if serverSideCopyBackends.contains(type) { return .serverSideCopyThenDelete }
        if streamingOnlyBackends.contains(type) { return .streamsThroughThisMac }
        return .unknown
    }

    /// Terminal backend type for `remoteName`, unwrapping the pass-through
    /// backends that inherit their move capability from what they wrap.
    ///
    /// Pure over the rclone config TEXT so it is testable without a Keychain,
    /// a Go library, or a network. `crypt` is the one that matters here: the
    /// owner's destinations are crypt remotes over pcloud, and asking "can
    /// crypt rename?" without following `remote =` answers the wrong question.
    /// Resolve a remote's backend type from `RcloneManager`'s ALREADY-PARSED
    /// remotes, falling back to the config text.
    ///
    /// The config-text path alone was not good enough in the field. A
    /// password-protected `rclone.conf` is an encrypted blob on disk, and
    /// `loadConfigFromAllSources` happily returns that blob when the Keychain
    /// copy is absent — so `configSection` found no `type =` for any remote,
    /// every backend resolved to "", and every destination was refused. The
    /// user saw five cards all claiming their storage could not do server-side
    /// moves, which was not true of any of them.
    ///
    /// `RcloneManager.remotes` is parsed from a source that has already dealt
    /// with decryption, so it answers when the raw text cannot. Alias/crypt
    /// chains are followed through `underlyingTarget`, the same way
    /// `BackupHealth.resolvedTypeIsCrypt` walks them.
    static func resolveBackendType(remotes: [Remote], config: String, remoteName: String?) -> String {
        guard let remoteName, !remoteName.isEmpty else { return "local" }
        let byName: [String: Remote] = Dictionary(
            remotes.compactMap { r in r.name.map { ($0, r) } },
            uniquingKeysWith: { a, _ in a }
        )
        let passthrough: Set<String> = ["crypt", "alias", "chunker", "compress", "sync"]
        var name = remoteName
        for _ in 0..<8 {
            guard let remote = byName[name] else { break }
            let type = remote.type.lowercased()
            guard passthrough.contains(type) else { return type }
            guard let target = remote.underlyingTarget, !target.isEmpty else { return type }
            guard let colon = target.firstIndex(of: ":") else { return "local" }
            let next = String(target[target.startIndex..<colon])
            if next.isEmpty { return "local" }
            name = next
        }
        // Fall through to the text parser — it still wins when the manager has
        // not loaded yet but a decrypted config is reachable.
        return resolveBackendType(config: config, remoteName: remoteName)
    }

    static func resolveBackendType(config: String, remoteName: String?) -> String {
        guard let remoteName, !remoteName.isEmpty else { return "local" }
        let passthrough: Set<String> = ["crypt", "alias", "chunker", "compress", "sync"]
        var name = remoteName
        // Bounded: a config with a cycle must terminate, not hang the UI.
        for _ in 0..<8 {
            let section = configSection(config: config, remoteName: name)
            guard let type = section["type"], !type.isEmpty else { return "" }
            guard passthrough.contains(type.lowercased()) else { return type.lowercased() }
            guard let wrapped = section["remote"], !wrapped.isEmpty else { return type.lowercased() }
            // `remote = Other:path` → follow `Other`. A bare path with no colon
            // is a local directory, which is what alias-over-local looks like.
            guard let colon = wrapped.firstIndex(of: ":") else { return "local" }
            let next = String(wrapped[wrapped.startIndex..<colon])
            if next.isEmpty { return "local" }
            name = next
        }
        return ""
    }

    /// Key/value pairs of one `[section]` of an rclone config. Pure, tolerant
    /// of comments and blank lines, stops at the next section header.
    static func configSection(config: String, remoteName: String) -> [String: String] {
        var result: [String: String] = [:]
        var inSection = false
        for raw in config.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                if inSection { break }
                inSection = String(line.dropFirst().dropLast()) == remoteName
                continue
            }
            guard inSection, !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if result[key] == nil { result[key] = value }
        }
        return result
    }

    // MARK: - Layout construction (pure)

    /// Build the layout from the TWO DIRECTORY LISTINGS the plan actually
    /// needs: the children of `<dest>`, and the children of `<dest>/Apps`.
    ///
    /// This is what the probe uses. It is the same `DestinationLayout` the
    /// recursive builder below produces and feeds the same unmodified `plan`,
    /// so every refusal, every ordering invariant and every emitted operation
    /// is decided by identical code either way — the difference is confined to
    /// whether subtree TOTALS are filled in or marked unknown.
    ///
    /// Type information here is BETTER than the recursive builder's, not worse:
    /// `isDirectory` comes straight off the backend's own row for each child,
    /// where the recursive builder had to infer it from a name having
    /// descendants (and so read an empty directory as a file).
    ///
    /// - Parameters:
    ///   - rootEntries: one level of `<dest>`.
    ///   - appsEntries: one level of `<dest>/Apps`. Pass nil when `Apps` is
    ///     absent OR is a file — in both cases there is nothing to list, and
    ///     `plan` refuses on `appsIsDirectory` before it ever reads this.
    ///   - listingComplete: false when either listing errored or came back at
    ///     the pagination cap, i.e. when a name may be missing. See the file
    ///     header on why a truncated top level cannot be planned from.
    static func makeShallowLayout(
        remote: String?,
        destinationPath: String,
        backendType: String,
        rootEntries: [DirectoryEntry],
        appsEntries: [DirectoryEntry]?,
        cloudDocsEntries: [DirectoryEntry]? = nil,
        listingComplete: Bool
    ) -> DestinationLayout {
        // A file child is fully measured by its own row: one file, that many
        // bytes. A directory child needs a walk nobody has done yet.
        func child(_ entry: DirectoryEntry) -> Child {
            entry.isDirectory
                ? Child(name: entry.name, isDirectory: true, byteCount: 0, fileCount: 0, sizeKnown: false)
                : Child(name: entry.name, isDirectory: false,
                        byteCount: max(0, entry.size), fileCount: 1, sizeKnown: true)
        }

        /// First row wins. A backend that reported a name twice would otherwise
        /// produce two operations with the same id and the same target.
        func children(_ entries: [DirectoryEntry]) -> [Child] {
            var seen = Set<String>()
            return entries
                .filter { !$0.name.isEmpty && seen.insert($0.name).inserted }
                .map(child)
                .sorted { $0.name < $1.name }
        }

        let appsEntry = rootEntries.first { $0.name == appsFolderName }
        return DestinationLayout(
            remote: remote,
            destinationPath: normalizedPath(destinationPath),
            backendType: backendType,
            capability: capability(forBackendType: backendType),
            rootChildren: children(rootEntries),
            appsChildren: appsEntries.map(children),
            cloudDocsChildNames: cloudDocsEntries.map { Set($0.map(\.name)) },
            appsIsDirectory: appsEntry?.isDirectory ?? false,
            listingComplete: listingComplete
        )
    }

    /// Roll a flat recursive listing of `<dest>` up into the two directory
    /// levels the planner reasons about.
    ///
    /// Sizes and counts are subtree totals per top-level name, which is what
    /// makes the plan able to say what each move costs. Directories contribute
    /// no bytes and no file count — only leaf entries do — so a backend that
    /// reports directory sizes cannot inflate the totals.
    static func makeLayout(
        remote: String?,
        destinationPath: String,
        backendType: String,
        entries: [RemoteEntry],
        listingComplete: Bool
    ) -> DestinationLayout {
        var rootOrder: [String] = []
        var rootIsDir: [String: Bool] = [:]
        var rootBytes: [String: Int64] = [:]
        var rootFiles: [String: Int] = [:]

        var appsExists = false
        var appsIsDirectory = false
        var appsOrder: [String] = []
        var appsIsDir: [String: Bool] = [:]
        var appsBytes: [String: Int64] = [:]
        var appsFiles: [String: Int] = [:]

        for entry in entries {
            let components = entry.path
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .components(separatedBy: "/")
                .filter { !$0.isEmpty }
            guard let top = components.first else { continue }

            if rootIsDir[top] == nil {
                rootOrder.append(top)
                // A name seen first as an ancestor of something is a directory
                // regardless of how the backend typed the entry itself.
                rootIsDir[top] = components.count > 1 ? true : entry.isDirectory
            } else if components.count > 1 {
                rootIsDir[top] = true
            }
            if !entry.isDirectory {
                rootBytes[top, default: 0] += entry.size
                rootFiles[top, default: 0] += 1
            }

            guard top == appsFolderName else { continue }
            appsExists = true
            if components.count > 1 || entry.isDirectory { appsIsDirectory = true }
            guard components.count > 1 else { continue }
            let child = components[1]
            if appsIsDir[child] == nil {
                appsOrder.append(child)
                appsIsDir[child] = components.count > 2 ? true : entry.isDirectory
            } else if components.count > 2 {
                appsIsDir[child] = true
            }
            if !entry.isDirectory && components.count > 1 {
                appsBytes[child, default: 0] += entry.size
                appsFiles[child, default: 0] += 1
            }
        }

        let rootChildren = rootOrder.map {
            Child(name: $0, isDirectory: rootIsDir[$0] ?? false,
                  byteCount: rootBytes[$0] ?? 0, fileCount: rootFiles[$0] ?? 0)
        }
        let appsChildren: [Child]? = appsExists
            ? appsOrder.map {
                Child(name: $0, isDirectory: appsIsDir[$0] ?? false,
                      byteCount: appsBytes[$0] ?? 0, fileCount: appsFiles[$0] ?? 0)
            }
            : nil

        return DestinationLayout(
            remote: remote,
            destinationPath: normalizedPath(destinationPath),
            backendType: backendType,
            capability: capability(forBackendType: backendType),
            rootChildren: rootChildren.sorted { $0.name < $1.name },
            appsChildren: appsChildren?.sorted { $0.name < $1.name },
            appsIsDirectory: appsExists ? appsIsDirectory : false,
            listingComplete: listingComplete
        )
    }

    // MARK: - Planning (pure)

    /// Decide what to do with one destination. Pure.
    ///
    /// - Parameters:
    ///   - layout: what a listing of `<dest>` actually showed.
    ///   - journal: a prior, unfinished reshape of THIS destination, if any.
    ///     Its only load-bearing field is `createdCloudDocsFolder`: it is what
    ///     separates "resuming our own work" from "the user already has a
    ///     folder by that name", and those two must never be confused.
    static func plan(layout: DestinationLayout, journal: Journal? = nil) -> Plan {
        /// Leftovers from an interrupted repair, to be parked rather than
        /// chosen between. Filled by the journal check below.
        var duplicatesToSetAside: [String] = []
        var plan = Plan(
            destinationKey: layout.key,
            remote: layout.remote,
            destinationPath: layout.destinationPath,
            backendType: layout.backendType,
            capability: layout.capability
        )
        let ourJournal = (journal?.destinationKey == layout.key && journal?.isFinished == false) ? journal : nil
        plan.resumed = ourJournal != nil
        plan.alreadyDoneCount = ourJournal?.completedOperationIDs.count ?? 0

        // 1. The observation itself has to be trustworthy before anything it
        //    says can be acted on.
        guard layout.listingComplete else {
            plan.refusals.append(.listingIncomplete)
            return plan
        }

        // 2. The backend has to be able to move without a round trip.
        switch layout.capability {
        case .streamsThroughThisMac:
            plan.refusals.append(.backendCannotMoveServerSide(type: layout.backendType))
            return plan
        case .unknown:
            plan.refusals.append(.backendUnrecognized(type: layout.backendType))
            return plan
        case .serverSideRename, .serverSideCopyThenDelete:
            break
        }

        let root = layout.rootChildren
        guard !root.isEmpty else {
            plan.refusals.append(.destinationEmpty)
            return plan
        }

        let rootNames = Set(root.map(\.name))
        let hasApps = rootNames.contains(appsFolderName)
        let hasCloudDocs = rootNames.contains(cloudDocsFolderName)

        // 3. Reserved names at `<dest>` — the app's own folders and any version
        //    store. These are not CloudDocs content, so they are never demoted;
        //    they are also already at the level the unified layout wants, since
        //    `<dest>` is the destination root before and after. So they are
        //    LEFT IN PLACE: no operation, no refusal. See the reserved-names
        //    section above for why refusing the destination over them was the
        //    bug rather than the protection.
        let reservedAtRoot = root.map(\.name).filter { reservedRole($0) != .content }.sorted()
        plan.leftInPlace = reservedAtRoot

        // 4. The finished shape: CloudDocs present, Apps gone. Zero operations,
        //    no refusal — re-running a completed reshape is a no-op, which is
        //    the idempotence property this whole design rests on.
        if hasCloudDocs && !hasApps {
            plan.alreadyReshaped = true
            return plan
        }

        // 5. A CloudDocs folder we did not create is somebody else's data.
        if hasCloudDocs && !(ourJournal?.createdCloudDocsFolder ?? false) {
            plan.refusals.append(.cloudDocsFolderAlreadyExists)
            return plan
        }

        guard hasApps else {
            plan.refusals.append(.appsFolderMissing)
            return plan
        }
        guard layout.appsIsDirectory else {
            plan.refusals.append(.appsIsNotADirectory)
            return plan
        }

        let allAppsChildren = layout.appsChildren ?? []

        // 6. `Apps` empty with nothing recorded as promoted means we cannot
        //    tell a seeded companion from a stray folder. During a RESUME an
        //    empty `Apps` is expected — every promotion already happened.
        let promotedAlready = (ourJournal?.completedOperationIDs ?? []).contains { $0.hasPrefix("promote:") }
        if allAppsChildren.isEmpty && !promotedAlready {
            plan.refusals.append(.appsFolderEmpty)
            return plan
        }

        // 7. Shape of `Apps` itself.
        if allAppsChildren.contains(where: { $0.name == cloudDocsFolderName }) {
            plan.refusals.append(.cloudDocsContainerInsideApps)
            return plan
        }
        // A LOOSE FILE INSIDE `Apps` IS NOT A REASON TO REFUSE.
        //
        // This used to stop the whole repair with "we don't know where they
        // belong afterwards" — and the file that tripped it on a real machine
        // was `.DS_Store`. Both halves of that were wrong.
        //
        // We DO know where a file directly inside `Apps` belongs. `Apps` is the
        // companion job's picture of `~/Library/Mobile Documents`, and the
        // unified job backs that same folder up to `<dest>` itself, so
        // `Apps/<file>` is `<dest>/<file>` afterwards — exactly the move a
        // container gets. It is promoted like one, as a file (`isDirectory`
        // comes off the listing row, and `perform` already moves files as
        // files). A name that is also taken at `<dest>` is caught by the same
        // collision check that guards containers, below.
        //
        // And a system file is not data at all. Promoting `.DS_Store` would
        // only invite a collision with the one at the top of iCloud Drive, so
        // those are parked in the holding folder instead: nothing deleted,
        // nothing in the way, `Apps` free to be removed.
        let systemFilesInApps = allAppsChildren
            .filter { !$0.isDirectory && isSystemFile($0.name) }
        let appsChildren = allAppsChildren
            .filter { $0.isDirectory || !isSystemFile($0.name) }

        // 7b. Reserved names INSIDE `Apps`. `Apps` is removed at the end, so
        //     unlike the ones at `<dest>` these cannot simply be left alone —
        //     each needs somewhere to land, and the two roles land differently.
        //
        //     A version store cannot land anywhere: moving it is the one thing
        //     the file's invariant forbids, because every recorded version is a
        //     fully-qualified pointer at those exact bytes.
        let versionStoresInApps = appsChildren
            .map(\.name)
            .filter { reservedRole($0) == .versionStore }
            .sorted()
        if !versionStoresInApps.isEmpty {
            plan.refusals.append(.versionStoreInsideAppsFolder(names: versionStoresInApps))
            return plan
        }

        //     An app-owned folder lands at `<dest>` under its own name when
        //     that name is free, and under its sidecar name when it is not.
        //     Both taken means two folders full of data and no free name to
        //     separate them into, which is the one thing left to refuse.
        //
        //     A name another promotion has already claimed counts as occupied.
        //     Without that, `Apps` holding both `.enterspace` and
        //     `.enterspace-from-Apps` against a `<dest>` that holds
        //     `.enterspace` would send the first to the sidecar and the second
        //     to the same sidecar — two moves onto one path.
        var promotionTargetNames: [String: String] = [:]
        var unseparable: [String] = []
        var claimed = rootNames
        for child in appsChildren where reservedRole(child.name) == .appOwned {
            if !claimed.contains(child.name) {
                promotionTargetNames[child.name] = child.name
                claimed.insert(child.name)
            } else if !claimed.contains(sidecarName(for: child.name)) {
                promotionTargetNames[child.name] = sidecarName(for: child.name)
                claimed.insert(sidecarName(for: child.name))
            } else {
                unseparable.append(child.name)
            }
        }
        if !unseparable.isEmpty {
            plan.refusals.append(.reservedNameAtDestination(names: unseparable.sorted()))
            return plan
        }

        // 8. Who at `<dest>` is still CloudDocs content waiting to be demoted?
        //
        //    Before the demote phase finished: everything except `Apps` and
        //    `com~apple~CloudDocs`, because no container has been promoted yet.
        //    After it finished: NOBODY — every remaining name at `<dest>` is a
        //    container that promotion already moved there, and demoting one
        //    would refile app data as iCloud Drive content with no error
        //    anywhere. See `Journal.demotePhaseCompletedAt`.
        //
        //    Reserved names are excluded outright and in either phase: they are
        //    not CloudDocs content, they are already at the right level, and
        //    they stay exactly where they were found.
        let otherRootNames = root
            .map(\.name)
            .filter { $0 != appsFolderName && $0 != cloudDocsFolderName }
        let demotePhaseDone = ourJournal?.demotePhaseIsComplete ?? false
        let demotableNames = demotePhaseDone
            ? []
            : otherRootNames.filter { reservedRole($0) == .content }

        // Collisions between a container and a CloudDocs child. Only meaningful
        // while demotions remain: once they are done, the names at `<dest>` are
        // promoted containers, which by construction cannot collide with the
        // containers still inside `Apps`.
        let collisions = Set(demotableNames).intersection(Set(appsChildren.map(\.name))).sorted()
        if !collisions.isEmpty {
            plan.refusals.append(.nameCollision(names: collisions))
            return plan
        }

        // 9. The journal must agree with the tree. It claims an operation
        //    finished; if that operation's SOURCE is still sitting there, then
        //    either the journal is wrong or a second copy exists, and choosing
        //    between two copies of a user's only offsite backup is not a
        //    decision this code gets to make.
        if let ourJournal {
            var contradictions: [String] = []
            /// Names the journal claims were moved that are simply still at the
            /// source, with no second copy. The record is wrong, not the tree.
            var staleRecords: [String] = []
            /// Names found in BOTH places. A different refusal, because the
            /// advice for it is the opposite of the stale-record advice.
            var duplicates: [String] = []
            for id in ourJournal.completedOperationIDs {
                if id.hasPrefix("demote:") {
                    let name = String(id.dropFirst("demote:".count))
                    // Checked against the RAW top level, not the demote
                    // candidates: after the demote phase there are no
                    // candidates, and "recorded as demoted but still at the top
                    // level" is exactly the contradiction worth catching.
                    if otherRootNames.contains(name) {
                        // TWO COPIES, OR A STALE RECORD? THE DIFFERENCE IS
                        // WHETHER IT IS ALSO INSIDE com~apple~CloudDocs.
                        //
                        // This used to refuse either way, because the dry run
                        // never looked in there — so a repair whose move simply
                        // never finished was blocked with a paragraph asking the
                        // user to go and check by hand. It can check itself.
                        //
                        // Present in both places is the dangerous one and still
                        // refuses: choosing between two copies of an only
                        // offsite backup is not this code's decision. Present
                        // only at the top level means the move did not happen,
                        // the record is stale, and the right answer is to plan
                        // the move again — which is exactly what dropping the
                        // record does.
                        if let inCloudDocs = layout.cloudDocsChildNames {
                            if inCloudDocs.contains(name) {
                                duplicates.append(name)
                            } else {
                                staleRecords.append(name)
                            }
                        } else {
                            contradictions.append("‘\(name)’ was recorded as moved into \(cloudDocsFolderName) but is still at the top level")
                        }
                    }
                } else if id.hasPrefix("promote:") {
                    let name = String(id.dropFirst("promote:".count))
                    if appsChildren.contains(where: { $0.name == name }) {
                        contradictions.append("‘\(name)’ was recorded as moved out of \(appsFolderName) but is still inside it")
                    }
                }
            }
            if !duplicates.isEmpty {
                // SET THEM ASIDE RATHER THAN CHOOSE BETWEEN THEM.
                //
                // Refusing was safe and it was also a dead end: it left the
                // destination permanently unrepairable until somebody did
                // storage surgery by hand, which is a poor thing to ask of
                // someone whose backup is the thing at stake.
                //
                // There is a third answer, and it is the one a careful person
                // would pick: move the top-level copy into a dated holding
                // folder inside the destination. Nothing is deleted, nothing is
                // overwritten, both copies survive, the choice is still the
                // user's to make later — and the repair is no longer blocked on
                // making it now.
                //
                // The copy inside com~apple~CloudDocs is the one left in place
                // because that is where every other item is being moved to; the
                // top-level one is the leftover from the interrupted attempt.
                duplicatesToSetAside = duplicates.sorted()
            }
            if !contradictions.isEmpty {
                plan.refusals.append(.journalContradictsTree(details: contradictions.sorted()))
                return plan
            }
            if !staleRecords.isEmpty {
                // Recorded as done, demonstrably not done, and not duplicated:
                // the record is the only thing that is wrong. Planning proceeds
                // and the moves are simply re-planned.
                plan.notes.append("A previous repair recorded \(staleRecords.sorted().joined(separator: ", ")) as moved, but they are still at the top level and are NOT inside \(cloudDocsFolderName). The record was wrong, not the folder tree, so these are planned again.")
            }
        }

        // 10. Emit. ORDER IS THE SAFETY PROPERTY — see the file header.
        let destination = layout.destinationPath

        // Duplicates go first: while a name exists at BOTH the top level and
        // inside com~apple~CloudDocs, no demote of that name can be planned —
        // it would move one onto the other. Setting the leftover aside clears
        // the collision before anything else runs.
        if !duplicatesToSetAside.isEmpty {
            let holding = joined(joined(destination, reservedHoldingFolder), interruptedRepairFolderName)
            for name in duplicatesToSetAside {
                let child = root.first { $0.name == name }
                plan.operations.append(Operation(
                    id: Operation.makeID(kind: .setAsideDuplicate, name: name),
                    kind: .setAsideDuplicate,
                    sourcePath: joined(destination, name),
                    targetPath: joined(holding, name),
                    isDirectory: child?.isDirectory ?? false,
                    byteCount: child?.byteCount ?? 0,
                    fileCount: child?.fileCount ?? 0
                ))
            }
            plan.notes.append("An earlier repair here was interrupted after copying and before removing the originals, so \(duplicatesToSetAside.joined(separator: ", ")) exist in two places. Nothing is deleted: the leftover copy at the top level is moved to ‘\(reservedHoldingFolder)/\(interruptedRepairFolderName)’ at this destination, the copy inside ‘\(cloudDocsFolderName)’ is kept, and you can compare or remove them whenever you like.")
        }
        let cloudDocsPath = joined(destination, cloudDocsFolderName)
        let appsPath = joined(destination, appsFolderName)

        if !hasCloudDocs {
            plan.operations.append(Operation(
                id: Operation.makeID(kind: .createCloudDocsFolder, name: cloudDocsFolderName),
                kind: .createCloudDocsFolder,
                sourcePath: cloudDocsPath,
                targetPath: cloudDocsPath,
                isDirectory: true,
                byteCount: 0,
                fileCount: 0
            ))
        }

        // A name being set aside must NOT also be demoted: the copy inside
        // com~apple~CloudDocs is already there, and demoting the top-level one
        // would move it straight onto that copy — the collision this whole
        // branch exists to avoid.
        let setAsideSet = Set(duplicatesToSetAside)
        let demotableSet = Set(demotableNames).subtracting(setAsideSet)
        for child in root where demotableSet.contains(child.name) {
            plan.operations.append(Operation(
                id: Operation.makeID(kind: .demote, name: child.name),
                kind: .demote,
                sourcePath: joined(destination, child.name),
                targetPath: joined(cloudDocsPath, child.name),
                isDirectory: child.isDirectory,
                byteCount: child.byteCount,
                fileCount: child.fileCount,
                sizeKnown: child.sizeKnown
            ))
        }

        for child in appsChildren {
            // Ordinary containers (and loose files) keep their name; a reserved folder uses the
            // landing name resolved in step 7b, which may be its sidecar.
            let targetName = promotionTargetNames[child.name] ?? child.name
            plan.operations.append(Operation(
                id: Operation.makeID(kind: .promote, name: child.name),
                kind: .promote,
                sourcePath: joined(appsPath, child.name),
                targetPath: joined(destination, targetName),
                isDirectory: child.isDirectory,
                byteCount: child.byteCount,
                fileCount: child.fileCount,
                sizeKnown: child.sizeKnown
            ))
        }

        // System files last among the moves: they are the only thing that can
        // still be inside `Apps` once every promotion is done, and parking them
        // is what lets the removal below find the folder empty.
        if !systemFilesInApps.isEmpty {
            let holding = joined(joined(destination, reservedHoldingFolder), systemFilesFolderName)
            for child in systemFilesInApps {
                plan.operations.append(Operation(
                    id: Operation.makeID(kind: .setAsideSystemFile, name: child.name),
                    kind: .setAsideSystemFile,
                    sourcePath: joined(appsPath, child.name),
                    targetPath: joined(holding, child.name),
                    isDirectory: false,
                    byteCount: child.byteCount,
                    fileCount: child.fileCount,
                    sizeKnown: child.sizeKnown
                ))
            }
            plan.notes.append("‘\(appsFolderName)’ holds \(systemFilesInApps.map(\.name).sorted().joined(separator: ", ")) — files macOS leaves in folders, not backup content. Nothing is deleted: they are moved to ‘\(reservedHoldingFolder)/\(systemFilesFolderName)’ at this destination so ‘\(appsFolderName)’ can be removed.")
        }

        plan.operations.append(Operation(
            id: Operation.makeID(kind: .removeAppsFolder, name: appsFolderName),
            kind: .removeAppsFolder,
            sourcePath: appsPath,
            targetPath: nil,
            isDirectory: true,
            byteCount: 0,
            fileCount: 0
        ))

        return plan
    }

    /// The invariants the emitted order must satisfy, as a checkable list
    /// rather than as a comment. Returns the violations; empty means sound.
    ///
    /// Enforced by a test rather than only asserted here, because the ONE bug
    /// this whole file can produce that no error message would ever surface is
    /// a promotion that runs before a demotion and gets swept into
    /// `com~apple~CloudDocs` behind it.
    static func validateOrdering(_ plan: Plan) -> [String] {
        var problems: [String] = []
        let kinds = plan.operations.map(\.kind)

        if let firstPromote = kinds.firstIndex(of: .promote),
           let lastDemote = kinds.lastIndex(of: .demote),
           lastDemote > firstPromote {
            problems.append("a demote runs after a promote — the promoted item would be swept into \(cloudDocsFolderName)")
        }
        if let mkdir = kinds.firstIndex(of: .createCloudDocsFolder),
           let firstDemote = kinds.firstIndex(of: .demote),
           mkdir > firstDemote {
            problems.append("a demote runs before its target folder is created")
        }
        if let rmdir = kinds.firstIndex(of: .removeAppsFolder), rmdir != kinds.count - 1 {
            problems.append("the \(appsFolderName) folder is removed before the work that reads it is finished")
        }
        if kinds.contains(.promote) && !kinds.contains(.removeAppsFolder) {
            problems.append("containers are promoted but \(appsFolderName) is never removed")
        }
        // No two operations may write the same target, and no operation's
        // source may be another's target — either would mean one step consuming
        // what a later step needs.
        var targets = Set<String>()
        for operation in plan.operations {
            guard let target = operation.targetPath, operation.kind != .createCloudDocsFolder else { continue }
            if !targets.insert(target).inserted {
                problems.append("two operations write to \(target)")
            }
        }
        for operation in plan.operations where operation.kind == .demote || operation.kind == .promote {
            if targets.contains(operation.sourcePath) {
                problems.append("\(operation.sourcePath) is both moved from and moved to")
            }
        }
        return problems
    }

    // MARK: - Preflight (pure)

    /// Everything that must be true about the CONFIGURATION — as opposed to the
    /// destination tree — before a reshape may start.
    ///
    /// Pure, and separate from `plan` on purpose: these are facts about the
    /// sync list and what is running, not about bytes at a remote, and they are
    /// the two constraints whose violation is catastrophic rather than merely
    /// wrong (a sync racing the reshape; a reshape whose collapse can't follow).
    ///
    /// - Parameters:
    ///   - syncs: the full sync list.
    ///   - destinationKey: `"remote:path"` of the primary's destination.
    ///   - runningSyncIDs: ids with an execution in flight right now.
    ///   - mobileDocumentsBookmark: what the collapse would inherit if the
    ///     companion has no bookmark of its own.
    static func preflight(
        syncs: [ScheduledSync],
        destinationKey: String,
        runningSyncIDs: Set<UUID>,
        mobileDocumentsBookmark: Data?
    ) -> [Refusal] {
        guard let pair = pair(in: syncs, destinationKey: destinationKey) else {
            return [.pairNotFound]
        }

        var refusals: [Refusal] = []

        let running = [pair.primary, pair.companion]
            .filter { runningSyncIDs.contains($0.id) }
            .map(\.name)
        if !running.isEmpty {
            refusals.append(.syncIsRunning(names: running))
        }

        // The reshape is only worth doing if the collapse follows it. Ask the
        // migration, with this destination pre-declared as reshaped, whether it
        // would actually merge this pair — and refuse BEFORE moving a byte if
        // the answer is no. Otherwise a successful reshape would leave the
        // destination in the unified shape with two jobs still writing the old
        // one, which is the worst state of all three.
        let migrationPlan = ICloudBackupMigration.plan(
            for: syncs,
            mobileDocumentsBookmark: mobileDocumentsBookmark,
            reshapedDestinations: [destinationKey]
        )
        let collapses = migrationPlan.collapses.contains {
            $0.survivingSyncID == pair.primary.id && $0.retiredSyncID == pair.companion.id
        }
        if !collapses {
            let reason = migrationPlan.refusals
                .first { $0.syncIDs.contains(pair.primary.id) }
                .map { $0.explanation } ?? "the merge step did not produce a plan for this pair."
            refusals.append(.collapseWouldNotFollow(reason: reason))
        }

        return refusals
    }

    /// The `<primary, companion>` pair whose primary lands at `destinationKey`.
    /// Mirrors `ICloudBackupMigration.plan`'s matching exactly — a pair it would
    /// not recognise is a pair this must not reshape.
    static func pair(
        in syncs: [ScheduledSync],
        destinationKey key: String
    ) -> (primary: ScheduledSync, companion: ScheduledSync)? {
        let local = syncs.filter { $0.sourceRemote == nil }
        guard let primary = local.first(where: {
            ICloudDriveBackupTemplate.isCloudDocsRooted($0.sourcePath)
                && Self.destinationKey(for: $0) == key
        }) else { return nil }

        let expectedApps = ICloudBackupMigration.appDataDestinationPath(
            forPrimaryDestination: primary.destinationPath
        )
        let companions = local.filter {
            ICloudDriveBackupTemplate.isMobileDocumentsRooted($0.sourcePath)
                && ICloudDriveBackupTemplate.excludesCloudDocs($0.filters)
                && $0.destinationRemote == primary.destinationRemote
                && normalizedPath($0.destinationPath) == normalizedPath(expectedApps)
        }
        // More than one companion is `ICloudBackupMigration.multipleCompanions`
        // territory: merging one strands the other. Not ours to disambiguate.
        guard companions.count == 1, let companion = companions.first else { return nil }
        return (primary, companion)
    }

    /// Every destination that has a reshapeable-looking pair, in sync order.
    /// This is the candidate list the dry run probes; it makes no claim that
    /// any of them WILL reshape.
    static func candidateDestinationKeys(in syncs: [ScheduledSync]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for sync in syncs where sync.sourceRemote == nil
            && ICloudDriveBackupTemplate.isCloudDocsRooted(sync.sourcePath) {
            let key = destinationKey(for: sync)
            guard pair(in: syncs, destinationKey: key) != nil else { continue }
            if seen.insert(key).inserted { result.append(key) }
        }
        return result
    }

    // MARK: - Reading destinations under a time bound (pure policy)
    //
    //  WHY A BOUND EXISTS AT ALL, AND WHY IT IS NOT A CANCELLATION
    //  ----------------------------------------------------------
    //  The probe reads its destinations one at a time, because every entry
    //  point of `DirectRcloneInterface` hands its work to ONE serial
    //  `goOperationsQueue` (concurrent access to the Go library is not safe).
    //  That is fine right up until a destination cannot be reached: the owner's
    //  destinations include `__device_<uuid>__…` remotes, which are folders on
    //  a Mac — this one or another one — and a listing of a folder on a dead
    //  network mount blocks in the KERNEL. It is not slow; it is stopped.
    //
    //  Two facts decide the shape of everything below:
    //
    //    1. There is no rclone-side deadline available here. `listFiles` takes
    //       a remote, a path and a completion. It has no timeout parameter, no
    //       cancellation token, and it calls into Go SYNCHRONOUSLY on the
    //       shared serial queue. Nothing in this file can interrupt it.
    //    2. Therefore a Swift-side bound is a RACE, NOT A CANCELLATION. When it
    //       expires we stop WAITING; the Go call keeps running and keeps the
    //       serial queue. Issuing the next listing behind it would block for
    //       exactly as long and then report a perfectly healthy destination as
    //       unreachable — a false accusation about a backup, which is worse
    //       than the hang it replaced.
    //
    //  So the policy is: bound each listing; turn an expiry into a REFUSAL for
    //  that destination and move on; but before moving on, find out whether the
    //  queue was handed back. If it was not, the remaining destinations are
    //  recorded as NOT READ — with the name of what is holding the queue — and
    //  not one further Go call is issued. Everything stays listed with its own
    //  state; nothing is hidden, and nothing is guessed at.
    //
    //  `BoundedProbeSweep` is that policy, and it is pure: it is handed
    //  closures for "read one", "is the queue still held", "has the user
    //  cancelled" and "am I out of time", so a test can drive every branch
    //  without a remote, a network, or a Go library.

    /// What one attempt at reading a destination did.
    enum ProbeAttempt: Equatable {
        /// A plan exists. It may be full of refusals — that is still a plan.
        case planned
        /// A listing did not come back inside its bound. The Go call behind it
        /// is STILL RUNNING and still holds the shared serial queue.
        case timedOut
        /// The user cancelled while this destination was being read.
        case cancelled
    }

    /// Why a destination was never attempted. Each one becomes a visible state
    /// on that destination's row — never a silent omission from the list.
    enum ProbeSkipReason: Equatable {
        case cancelled
        /// An earlier destination's listing has not come back, so the shared
        /// serial queue is still occupied by it.
        case blocked(by: String)
        /// The whole dry run ran out of its time budget.
        case outOfTime
    }

    /// A destination whose listing blew its bound.
    ///
    /// Phrased as a clause because `destinationUnreadable` wraps it in "The
    /// destination couldn't be read: …  Nothing was changed."
    static func listingTimedOutRefusal(path: String, seconds: Int) -> Refusal {
        .destinationUnreadable(
            message: "listing ‘\(path)’ did not answer within \(seconds) seconds, so it was left unread and the dry run moved on."
        )
    }

    /// A destination that was never asked because some OTHER rclone operation
    /// — usually a backup run reading a whole tree — held the shared serial
    /// queue for the entire wait.
    ///
    /// Deliberately says nothing about the destination, because nothing was
    /// asked of it. The previous wording blamed whichever destination happened
    /// to be first in line, which was both false and unactionable.
    static func listingQueueBusyRefusal(occupant: String?, seconds: Int) -> Refusal {
        let what = occupant.map { "‘\($0)’" } ?? "another rclone operation"
        return .destinationUnreadable(
            message: "it was never asked: \(what) held the shared rclone queue for the whole \(seconds)-second wait, and every request in the app takes its turn on that one queue. This says nothing about the destination itself — a backup run reading a large tree can hold it for several minutes. Check again once that finishes."
        )
    }

    /// A destination that was never asked, because an earlier one is still
    /// holding the single queue every rclone call shares.
    static func listingBlockedRefusal(by blocker: String) -> Refusal {
        .destinationUnreadable(
            message: "it was never read — ‘\(blocker)’ is still not answering, and every rclone request shares one queue behind it. Nothing was asked of this destination, so nothing is known about it. Run the dry run again once that destination responds or the app is restarted."
        )
    }

    /// A destination the dry run ran out of time to reach.
    static func listingOutOfTimeRefusal(seconds: Int) -> Refusal {
        .destinationUnreadable(
            message: "the dry run reached its \(seconds)-second limit before this destination was read, so nothing is known about it. Run it again to pick up the rest."
        )
    }

    /// Remote name of a `remote:path` destination key. rclone remote names
    /// cannot contain a colon, so the FIRST colon is the separator.
    static func remoteName(ofKey key: String) -> String {
        guard let colon = key.firstIndex(of: ":") else { return key }
        return String(key[key.startIndex..<colon])
    }

    /// Path part of a `remote:path` destination key.
    static func path(ofKey key: String) -> String {
        guard let colon = key.firstIndex(of: ":") else { return "" }
        return String(key[key.index(after: colon)...])
    }

    /// Order the destinations so that the one most likely to be unreachable
    /// cannot gate the ones that almost certainly are not.
    ///
    /// This is a HEURISTIC ABOUT ORDER, NOT A FILTER. Every key handed in comes
    /// back out exactly once; nothing is dropped, nothing is hidden, and a
    /// destination that is dead still gets read and still gets its own row and
    /// its own refusal. All this buys is that the four healthy destinations are
    /// read BEFORE the dead one rather than behind it.
    ///
    /// Three tiers, stable within each:
    ///
    ///   0. remotes with no device prefix — a cloud provider configured on this
    ///      machine. Reachable unless the network is down.
    ///   1. `__device_<this device>__…` — a folder on THIS Mac. Usually
    ///      instant, but it is exactly the shape that goes dark when an
    ///      external or network volume is not mounted (the field report that
    ///      motivated this: `/Volumes/Arc` throwing 1517 "no such file or
    ///      directory" errors the same day).
    ///   2. `__device_<some other device>__…` — a folder on ANOTHER Mac of the
    ///      user's, which `BackupWatchdog.usesOfflineCapableEndpoint` already
    ///      treats as legitimately absent for long stretches. Most likely to be
    ///      offline, so it is read last.
    static func probeOrder(keys: [String], ownDevicePrefix: String) -> [String] {
        func tier(_ key: String) -> Int {
            let remote = remoteName(ofKey: key)
            guard remote.hasPrefix("__device_") else { return 0 }
            if !ownDevicePrefix.isEmpty && remote.hasPrefix(ownDevicePrefix) { return 1 }
            return 2
        }
        // enumerated() keeps it stable: same tier ⇒ original order preserved.
        return keys.enumerated()
            .sorted { lhs, rhs in
                let left = tier(lhs.element)
                let right = tier(rhs.element)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// Walks the destinations in order under the two rules a shared serial
    /// queue forces on anything that reads more than one of them.
    ///
    /// Deliberately generic over its effects so the policy — which is the part
    /// that can be wrong in a way nobody notices — is testable without rclone.
    struct BoundedProbeSweep {
        /// Read and plan ONE destination. Must never throw and never hang past
        /// its own bound; every failure mode of a read is a refusal in the plan
        /// it produces.
        var attempt: @MainActor (String) async -> ProbeAttempt
        /// True when a listing that already blew its bound is STILL holding the
        /// shared serial queue. Awaited because the honest answer needs a short
        /// grace period — a call that returns a second late did not wedge
        /// anything, and its successors deserve to be read.
        var queueIsStillHeld: @MainActor () async -> Bool
        var isCancelled: @MainActor () -> Bool
        /// True when the whole dry run has used its time budget.
        var isOutOfTime: @MainActor () -> Bool
        /// Record a destination that was never attempted, with its reason.
        var skip: @MainActor (String, ProbeSkipReason) -> Void

        /// - Parameter initiallyBlockedBy: a listing left over from a PREVIOUS
        ///   run that has still not come back. The queue is already held, so
        ///   this sweep must not issue a single call.
        @MainActor
        func run(keys: [String], initiallyBlockedBy: String? = nil) async {
            var blocker = initiallyBlockedBy
            for key in keys {
                if isCancelled() {
                    skip(key, .cancelled)
                    continue
                }
                if let blocker {
                    skip(key, .blocked(by: blocker))
                    continue
                }
                if isOutOfTime() {
                    skip(key, .outOfTime)
                    continue
                }
                switch await attempt(key) {
                case .planned:
                    continue
                case .cancelled:
                    skip(key, .cancelled)
                case .timedOut:
                    // The bound expired. Whether that is survivable depends
                    // entirely on whether the Go call let go of the queue.
                    if await queueIsStillHeld() { blocker = key }
                }
            }
        }
    }

    // MARK: - Version history

    /// What the reshape does to version history, and what it does not.
    ///
    /// Rendered VERBATIM in the confirmation UI above the button, because it is
    /// the one consequence of this operation that the user cannot see by
    /// looking at their files afterwards. See the file header for why the
    /// alternative — reshaping the snapshot trees to match — is worse rather
    /// than merely harder.
    ///
    /// - Parameters:
    ///   - primaryBackupDir / companionBackupDir: base paths as configured
    ///     (`.previous-versions/iCloud Drive`), nil when versioning is off.
    static func historyConsequence(
        remote: String?,
        primaryName: String,
        primaryBackupDir: String?,
        companionName: String,
        companionBackupDir: String?
    ) -> [String] {
        let remoteLabel = remote ?? "this destination"
        var lines: [String] = []

        lines.append("Previous versions are NOT moved, merged or deleted. Every old version stays exactly where it is now, on \(remoteLabel), and stays downloadable from there.")

        if let primaryBackupDir {
            lines.append("Old versions of iCloud Drive files remain at ‘\(primaryBackupDir)/<date>/…’, filed under the path they had before the reshape — without the ‘\(cloudDocsFolderName)/’ prefix the files now carry.")
        }
        if let companionBackupDir {
            lines.append("Old versions of app data remain at ‘\(companionBackupDir)/<date>/…’ and are unaffected: those paths already match the new layout.")
        }

        lines.append("The consequence: once ‘\(primaryName)’ runs for the first time after the merge, Time Portal will stop finding pre-reshape versions of iCloud Drive files when you browse that backup, because the paths it indexes have gained a ‘\(cloudDocsFolderName)/’ level and the old records did not. The files themselves are still on \(remoteLabel) and can still be fetched by path; it is the index entry that no longer lines up. Version history for ‘\(companionName)’ is unaffected, and new version history is recorded correctly from the first run after the merge.")

        lines.append("Reshaping the old snapshots to match was considered and rejected: each recorded version already stores the exact remote path its bytes live at, and moving those bytes would break every one of those pointers with no way to repair them. Leaving history where it is keeps the bytes findable.")

        return lines
    }

    // MARK: - Rendering

    /// The full plan, as text, exactly as the confirmation window shows it —
    /// and exactly what a test can assert on. Nothing runs that is not in here.
    static func render(_ plan: Plan) -> [String] {
        var lines: [String] = []
        lines.append("Destination: \(plan.destinationKey)")
        lines.append("Backend: \(plan.backendType)")

        switch plan.capability {
        case .serverSideRename:
            lines.append("Moves happen inside \(plan.remote ?? "the destination") as renames. No file data is transferred, and nothing is downloaded to this Mac.")
        case .serverSideCopyThenDelete:
            if plan.sizesAreMeasured {
                lines.append("This backend has no rename, so each move is a server-side copy followed by a delete. Nothing is downloaded to this Mac, but \(formatBytes(plan.totalBytes)) is re-written at the provider and will be billed and rate-limited accordingly.")
            } else {
                // The cost IS the byte total on this backend, so an unmeasured
                // plan must not read as a cheap one. It says the number is
                // missing, in the same breath as saying a number will be paid.
                //
                // It no longer says the destination cannot be confirmed. That
                // sentence turned a real, useful warning into a locked door:
                // the repair was withheld until a full recursive walk of every
                // moved folder had run, which on the destinations this exists
                // for is minutes of work to restate a cost the sentence has
                // already described in words. The warning stays; the gate is
                // gone, and measuring is offered rather than demanded.
                lines.append("This backend has no rename, so each move is a server-side copy followed by a delete. Nothing is downloaded to this Mac, but every byte moved is re-written at the provider and will be billed and rate-limited accordingly. HOW MANY BYTES THAT IS HAS NOT BEEN MEASURED — the dry run reads only the two folder levels it moves, not what is inside them. Measuring is optional and can be done before you start.")
            }
        case .streamsThroughThisMac:
            lines.append("This backend cannot move data without sending it through this Mac.")
        case .unknown:
            // NOT the same sentence as `.streamsThroughThisMac`. Sharing it
            // reported "Enter Space could not identify this storage" as
            // "this storage cannot do server-side moves" — a fact about our
            // knowledge dressed up as a fact about the backend. Every
            // destination read that way, which made a working setup look
            // categorically unsupported.
            if plan.backendType.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("Enter Space could not work out what kind of storage this is, so it will not guess whether a move here is server-side.")
            } else {
                lines.append("Enter Space does not recognise the ‘\(plan.backendType)’ backend, so it will not guess whether a move here is server-side.")
            }
        }

        if !plan.refusals.isEmpty {
            lines.append("NOTHING WILL BE CHANGED at this destination:")
            for refusal in plan.refusals { lines.append("  • \(refusal.explanation)") }
            return lines
        }

        // Said before the operation list, and said even when there is no
        // operation list, because a folder nobody mentions reads as a folder
        // nobody noticed.
        if !plan.leftInPlace.isEmpty {
            lines.append("Left exactly where \(plan.leftInPlace.count == 1 ? "it is" : "they are"), untouched: \(plan.leftInPlace.joined(separator: ", ")). \(plan.leftInPlace.count == 1 ? "That folder is" : "Those folders are") Enter Space's own record-keeping or your previous-version storage, already at the level the merged backup expects.")
        }

        if plan.alreadyReshaped {
            lines.append("Already reshaped — nothing to do.")
            return lines
        }

        if plan.resumed {
            lines.append("Resuming an interrupted reshape: \(plan.alreadyDoneCount) step\(plan.alreadyDoneCount == 1 ? "" : "s") already finished, \(plan.operations.count) remaining.")
        }

        let moves = "\(plan.moveCount) move\(plan.moveCount == 1 ? "" : "s")"
        if plan.sizesAreMeasured {
            lines.append("\(moves), \(plan.totalFiles) file\(plan.totalFiles == 1 ? "" : "s"), \(formatBytes(plan.totalBytes)) in total:")
        } else if plan.totalFiles > 0 {
            // Partly measured: files at the top level are counted by the
            // listing itself, folders are not. Stated as a floor, never as
            // a total.
            lines.append("\(moves). \(plan.unmeasuredMoveCount) of them \(plan.unmeasuredMoveCount == 1 ? "has" : "have") NOT been measured, so the real totals are larger than the \(plan.totalFiles) file\(plan.totalFiles == 1 ? "" : "s") and \(formatBytes(plan.totalBytes)) counted so far. Measuring is optional:")
        } else {
            lines.append("\(moves). Sizes have NOT been measured: the dry run reads only the two folder levels it moves, so it does not yet know how many files or bytes are inside each one. Measuring is optional and changes none of the moves below:")
        }
        for operation in plan.operations {
            lines.append("  \(operation.describe(capability: plan.capability))")
        }
        lines.append("Each move is checked at its destination before the next one starts. The only thing deleted is the empty ‘\(appsFolderName)’ folder at the end.")
        return lines
    }

    /// One line, for the list of what a single press of Repair will do. The
    /// full `render` stays one disclosure away; this is the default view.
    static func summaryLine(for plan: Plan, name: String) -> String {
        if plan.alreadyReshaped { return "\(name) — already merged, nothing to do." }
        let moves = "\(plan.moveCount) move\(plan.moveCount == 1 ? "" : "s")"
        var line = "\(name) — \(moves)"
        if plan.sizesAreMeasured && plan.totalBytes > 0 {
            line += ", \(formatBytes(plan.totalBytes))"
        }
        if plan.resumed {
            line += ", picking up where the last attempt stopped"
        }
        if plan.capability == .serverSideCopyThenDelete {
            line += ", re-written at the provider"
        }
        return line + "."
    }

    /// One line explaining why a destination is being skipped, headed by the
    /// name its owner gave it. A wall of trace is what this replaces.
    static func skipLine(for name: String, refusals: [Refusal]) -> String {
        guard let first = refusals.first else { return "\(name) — nothing to repair." }
        let extra = refusals.count > 1 ? " (\(refusals.count - 1) more reason\(refusals.count == 2 ? "" : "s") in the details)" : ""
        return "\(name) — \(first.explanation)\(extra)"
    }

    // MARK: - Repair progress (pure)
    //
    //  THE STATED GOAL IS THAT IT NEVER FEELS INFINITELY STUCK
    //  -------------------------------------------------------
    //  A reshape is a sequence of directory-level operations across a handful
    //  of destinations, and both numbers are known BEFORE the first one runs.
    //  So the bar is genuinely determinate: total steps is the sum over the
    //  queued destinations of their operation count plus one, and the plus one
    //  is real work rather than padding — after the last move each destination
    //  is re-listed to prove it reads back as reshaped and its pair is merged,
    //  and that tail is the slowest single step of the lot.
    //
    //  Pure and separate from the runner so the property that matters can be
    //  tested without a remote: progress only ever moves FORWARD. It is derived
    //  from `(destination index, step index)` through a prefix sum, so it is
    //  monotone by construction rather than by a `max()` bolted on at the end.

    /// Where a repair has got to, in the two units a person can hold at once:
    /// a fraction of the whole, and a sentence about right now.
    struct RepairProgress: Equatable {
        var completedSteps: Int
        var totalSteps: Int
        /// 1-based, for "on Stronghold — 2 of 3".
        var destinationNumber: Int
        var destinationCount: Int
        var destinationName: String
        /// 1-based within this destination.
        var stepNumber: Int
        var stepCount: Int
        /// "Moving Documents", in the user's terms.
        var stepDescription: String

        //  RETRY IS PART OF PROGRESS, NOT A SEPARATE STATE
        //  ----------------------------------------------
        //  A step being tried again is still that step, so it reports the same
        //  `completedSteps` — the bar must not advance for an attempt that has
        //  not succeeded and must not rewind because one failed. What changes is
        //  the sentence underneath, which is the whole point: a silent second
        //  attempt on a slow provider is indistinguishable from a hang, and
        //  "never feels infinitely stuck" is this window's stated requirement.
        /// 1-based attempt number for the step running right now.
        var attempt: Int = 1
        /// How many attempts this step is allowed in total. 1 when the step is
        /// not eligible for retry at all.
        var maxAttempts: Int = 1
        /// Seconds still to wait before the next attempt starts, while backing
        /// off. Nil whenever the step is actually working.
        var retryDelayRemaining: TimeInterval?

        /// Progress INSIDE one step, for a folder being relocated a child at a
        /// time. Nil whenever the step is a single provider-side rename, which
        /// is the fast, normal case and has no interior to report.
        ///
        /// This exists because "Step 1 of 74" was, for eight hours, a truthful
        /// and completely useless sentence: the whole folder was handed to one
        /// rclone call that walked tens of thousands of files internally, so
        /// nothing could move until it returned. See `moveFolder`.
        var childrenMoved: Int?
        var childrenTotal: Int?

        /// Bytes relocated so far in this step, and the bytes known to be in
        /// front of it. "Known" grows as directories are opened, the same way
        /// the item total does — a folder's contents are not counted until
        /// they have been listed, because inventing a number is worse than
        /// admitting the walk is still discovering one.
        ///
        /// NOT "transferred": these are provider-side moves and nothing
        /// crosses this Mac. The word matters — a user watching 40 GB tick past
        /// on a metered connection deserves to know it is not their bandwidth.
        var bytesMoved: Int64?
        var bytesKnown: Int64?
        /// Bytes per second over the recent past, nil until there is enough of
        /// a sample to be worth showing.
        var bytesPerSecond: Double?
        /// Seconds rclone thinks remain, when it can say.
        var etaSeconds: Double?
        /// Errors counted by the engine so far.
        var errorCount: Int = 0
        /// Which engine is doing this step. The two behave very differently and
        /// the user has no way to tell them apart otherwise — which is exactly
        /// the confusion of watching "0 of 10,005" and not knowing whether
        /// rclone is running at all.
        var engine: String?

        /// "4,312 of 11,203 items" — only when a step has an interior.
        var interiorLine: String? {
            guard let done = childrenMoved else { return nil }
            // A total of zero means NOT KNOWN. rclone does not count the tree
            // before moving it, so a fraction would be invented; a plain count
            // is the truth and still shows movement.
            if let total = childrenTotal, total > 0 {
                return "\(done.formatted()) of \(total.formatted()) items"
            }
            return "\(done.formatted()) item\(done == 1 ? "" : "s") moved"
        }

        /// "rclone move · 1,204 errors · about 12 min left" — the engine, what
        /// it is struggling with, and when it expects to be done.
        var engineLine: String? {
            var parts: [String] = []
            if let engine { parts.append(engine) }
            if errorCount > 0 { parts.append("\(errorCount.formatted()) skipped or failed") }
            if let eta = etaSeconds, eta > 0, eta.isFinite {
                let minutes = Int(eta / 60)
                parts.append(minutes >= 1 ? "about \(minutes) min left" : "under a minute left")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        /// "3.1 GB of 47.2 GB moved at the provider — 12.4 MB/s".
        var interiorBytesLine: String? {
            guard let moved = bytesMoved, moved > 0 else { return nil }
            var text = ICloudDestinationReshape.formatBytes(moved)
            if let known = bytesKnown, known > moved {
                text += " of \(ICloudDestinationReshape.formatBytes(known))"
            }
            text += " moved at the provider"
            if let rate = bytesPerSecond, rate > 0 {
                text += " — \(ICloudDestinationReshape.formatBytes(Int64(rate)))/s"
            }
            return text
        }


        /// 0…1. Never NaN, never above 1, never below 0 — a bar that overshoots
        /// reads as broken and a bar that divides by zero disappears.
        var fraction: Double {
            guard totalSteps > 0 else { return 0 }
            return min(1, max(0, Double(completedSteps) / Double(totalSteps)))
        }

        /// "Moving Documents on Stronghold — 4 of 22".
        var headline: String {
            "\(stepDescription) on \(destinationName) — \(stepNumber) of \(stepCount)"
        }

        /// "Step 7 of 46 overall".
        var overallLine: String {
            "Step \(min(completedSteps + 1, max(totalSteps, 1))) of \(totalSteps) overall"
        }

        var isRetrying: Bool { attempt > 1 }

        /// "Retrying step 4 of 22 — attempt 2 of 3". Nil on a first attempt, so
        /// the ordinary case says nothing about retries at all.
        var retryLine: String? {
            guard isRetrying else { return nil }
            return "Retrying step \(stepNumber) of \(stepCount) — attempt \(attempt) of \(maxAttempts)"
        }

        /// "Waiting 6 seconds before trying again." Shown only while the backoff
        /// is actually running, so a step that is working never claims to wait.
        var retryWaitLine: String? {
            guard let remaining = retryDelayRemaining, remaining > 0 else { return nil }
            let seconds = max(1, Int(remaining.rounded(.up)))
            return "Waiting \(seconds) second\(seconds == 1 ? "" : "s") before trying again."
        }
    }

    /// The queue a single press of Repair commits to, with the arithmetic that
    /// turns "destination 2, step 5" into a fraction of the whole.
    struct RepairSchedule: Equatable {
        struct Entry: Equatable {
            var destinationKey: String
            var destinationName: String
            /// Operations plus the verify-and-merge tail.
            var stepCount: Int
        }

        var entries: [Entry] = []

        init(entries: [Entry] = []) { self.entries = entries }

        /// Built from the plans as approved, so the total cannot drift from
        /// what will actually be run.
        init(plans: [(key: String, name: String, operationCount: Int)]) {
            entries = plans.map {
                Entry(destinationKey: $0.key, destinationName: $0.name,
                      stepCount: $0.operationCount + 1)
            }
        }

        var totalSteps: Int { entries.reduce(0) { $0 + $1.stepCount } }
        var destinationCount: Int { entries.count }

        /// Steps belonging to every destination BEFORE `index`. The prefix sum
        /// that makes progress monotone without remembering anything.
        func stepsBefore(destinationIndex index: Int) -> Int {
            entries.prefix(max(0, index)).reduce(0) { $0 + $1.stepCount }
        }

        /// - Parameters:
        ///   - destinationIndex: 0-based position in this schedule.
        ///   - stepIndex: 0-based position within that destination.
        ///   - attempt / maxAttempts: which try of this step is running. They
        ///     change the SENTENCE and nothing else — `completedSteps` is still
        ///     derived from the two indices alone, so a step tried three times
        ///     reports the same fraction all three times and the bar can neither
        ///     advance on a failure nor rewind on a retry.
        ///   - retryDelayRemaining: seconds left of a backoff, while waiting.
        func progress(
            destinationIndex: Int,
            stepIndex: Int,
            description: String,
            attempt: Int = 1,
            maxAttempts: Int = 1,
            retryDelayRemaining: TimeInterval? = nil
        ) -> RepairProgress? {
            guard entries.indices.contains(destinationIndex) else { return nil }
            let entry = entries[destinationIndex]
            let step = min(max(0, stepIndex), max(entry.stepCount - 1, 0))
            return RepairProgress(
                completedSteps: stepsBefore(destinationIndex: destinationIndex) + step,
                totalSteps: totalSteps,
                destinationNumber: destinationIndex + 1,
                destinationCount: entries.count,
                destinationName: entry.destinationName,
                stepNumber: step + 1,
                stepCount: entry.stepCount,
                stepDescription: description,
                attempt: max(1, attempt),
                maxAttempts: max(1, maxAttempts),
                retryDelayRemaining: retryDelayRemaining
            )
        }

        /// Everything done. Kept separate so the bar reaches its end rather
        /// than stopping one step short of it.
        func completed() -> RepairProgress {
            RepairProgress(
                completedSteps: totalSteps,
                totalSteps: totalSteps,
                destinationNumber: entries.count,
                destinationCount: entries.count,
                destinationName: entries.last?.destinationName ?? "",
                stepNumber: entries.last?.stepCount ?? 0,
                stepCount: entries.last?.stepCount ?? 0,
                stepDescription: "Finished"
            )
        }
    }

    // MARK: - Retry (pure)
    //
    //  WHY A SINGLE BLIP MUST NOT COST A 22-MOVE REPAIR
    //  ------------------------------------------------
    //  The remotes this feature runs against throw `connection lost`,
    //  `pcloud error: Internal error. Try again later. (5000)` and
    //  `chtimes …: no such file or directory` several times in a day. Aborting
    //  the whole reshape on the first of them leaves the destination
    //  half-reshaped — the exact state this feature works hardest to avoid — so
    //  a bounded, visible, re-verifying retry around ONE step is worth more than
    //  it costs.
    //
    //  WHAT MAY BE RETRIED, AND WHY THE LIST IS SO SHORT
    //  -------------------------------------------------
    //  Retrying is only ever safe for a failure that says NOTHING about the
    //  shape of the destination. Two families must never be retried:
    //
    //    * STRUCTURAL REFUSALS — a collision, a name already taken, a permission
    //      denial, "directory not empty". Retrying cannot change any of them, so
    //      it burns attempts and delays the honest failure card.
    //    * VERIFICATION MISMATCHES — "not there afterwards", "source still
    //      present after the move". These are claims about what is at the two
    //      paths. Re-issuing a move on top of them is how one folder becomes two
    //      divergent copies, which is the one outcome this file will not risk.
    //
    //  So the classifier is an ALLOWLIST with a deny pass in front of it, and its
    //  default is `structural`. An error nobody has classified fails the repair
    //  honestly rather than being tried three times on a guess.
    //
    //  AND EVERY RETRY RE-OBSERVES FIRST
    //  ---------------------------------
    //  A second attempt never assumes the first one did nothing: `reconciliation`
    //  turns a fresh verification of the SAME step into one of three answers —
    //  it landed after all (accept it, move on, never move twice), nothing
    //  landed (safe to repeat), or the two paths are in a state a repeat could
    //  damage (stop, structurally). That is what makes retrying an error like
    //  `chtimes …: no such file or directory` safe: that message comes from a
    //  step AFTER the bytes are placed, so the move may well have succeeded, and
    //  the re-observation is what decides rather than the message.

    /// May this failure be tried again?
    enum StepFailureKind: Equatable {
        /// Plausibly a blip: the network, the provider, the moment. Says nothing
        /// about the destination's shape.
        case transient
        /// A fact about the destination, or a mismatch between what was asked
        /// for and what is there. Retrying cannot help and may do harm.
        case structural
    }

    /// What a fresh verification of one step actually saw. The runner maps its
    /// own errors onto this so the DECISION stays pure and testable.
    enum VerificationOutcome: Equatable {
        /// The step's effect is present and its source is gone. It is done.
        case satisfied
        /// The step's effect is not there.
        case targetMissing
        /// The source is still where it was — for a move, alongside a target
        /// that already exists.
        case sourceStillPresent
        /// The move landed in full and the source folder is EMPTY — only the
        /// directory entry survives. Kept apart from `sourceStillPresent`
        /// because the ambiguity that makes THAT one a stopping point is
        /// absent here: an empty folder cannot be a second copy, so there is
        /// nothing to choose between and the step is safe to repeat.
        case emptySourceRemains
        /// The step itself is malformed, which is a programming error and never
        /// something to retry.
        case malformed
    }

    /// What to do with a step whose first attempt failed, given a fresh look.
    enum StepReconciliation: Equatable {
        /// It landed anyway. Record it and go on — do NOT perform it again.
        case done
        /// Nothing landed. Performing it again is safe.
        case repeatable
        /// The two paths are in a state where repeating could produce two
        /// copies, or destroy something. Stop and say so.
        case ambiguous
    }

    /// Given the kind of step and what a fresh verification saw, decide whether
    /// the step may be repeated.
    ///
    /// The `demote`/`promote` row is the one that matters: a move whose target
    /// is missing plainly did not happen, but a move whose SOURCE is still there
    /// is either a copy-without-delete or a move that never started — and those
    /// two are indistinguishable from the outside when the target also exists.
    /// A repeat would then move a folder onto a folder. So it is ambiguous, and
    /// ambiguous means stop.
    static func reconciliation(
        for kind: Operation.Kind,
        outcome: VerificationOutcome
    ) -> StepReconciliation {
        switch outcome {
        case .satisfied:
            return .done
        case .malformed:
            return .ambiguous
        case .emptySourceRemains:
            // Everything arrived and only an empty directory is left behind.
            // The "two copies" hazard that makes `sourceStillPresent`
            // ambiguous needs both paths to hold DATA, and one of them holds
            // none — so repeating is not a choice between copies, it is
            // another attempt at an rmdir. Safe for every kind: the move
            // re-runs against an empty source and does nothing but the
            // removal.
            return .repeatable
        case .targetMissing:
            // Nothing is at the target. Whatever the failure said, the effect of
            // this step is absent, so doing it again does exactly what it was
            // going to do the first time.
            return .repeatable
        case .sourceStillPresent:
            switch kind {
            case .setAsideDuplicate:
                // The whole point of this operation is that two copies exist.
                // Repeating it is safe: the holding folder is dated and the
                // move is the same move.
                return .repeatable
            case .setAsideSystemFile:
                // A Finder view file, not data. Whichever copy the repeat
                // leaves in the holding folder, nothing of the user's is at
                // stake.
                return .repeatable
            case .demote, .promote:
                // Target exists AND source exists. Two copies may be in play and
                // nothing in this file chooses between two copies.
                return .ambiguous
            case .removeAppsFolder:
                // "Source still present" for the rmdir just means the folder is
                // still there, i.e. the delete did not happen. Repeating is safe
                // because `perform` re-checks that it is empty first, and that
                // check is the thing protecting the data, not this one.
                return .repeatable
            case .createCloudDocsFolder:
                // The verification of a mkdir cannot produce this.
                return .ambiguous
            }
        }
    }

    /// The bound on retrying one step: how many attempts, and how long between
    /// them.
    ///
    /// Small on purpose. This is a repair the user is watching, three attempts
    /// spread over eight seconds is enough to ride out a dropped connection or a
    /// provider's "try again later", and anything longer turns a failure the
    /// user could act on into a window that looks hung.
    struct StepRetryPolicy: Equatable {
        /// Total attempts including the first. 1 disables retrying entirely.
        var maxAttempts: Int
        /// Wait before attempt 2.
        var firstDelay: TimeInterval
        /// Each subsequent wait is this many times the last.
        var multiplier: Double
        /// Ceiling on one wait, so a long chain cannot compound into minutes.
        var maxDelay: TimeInterval

        init(maxAttempts: Int = 3, firstDelay: TimeInterval = 2, multiplier: Double = 3, maxDelay: TimeInterval = 20) {
            self.maxAttempts = max(1, maxAttempts)
            self.firstDelay = max(0, firstDelay)
            self.multiplier = max(1, multiplier)
            self.maxDelay = max(0, maxDelay)
        }

        /// 3 attempts, 2s then 6s. Eight seconds of added wall clock per step in
        /// the worst case, and zero in the ordinary one.
        static let standard = StepRetryPolicy()

        /// Seconds to wait before `attempt` (1-based) starts. Zero for the first
        /// attempt, which never waits.
        func delay(beforeAttempt attempt: Int) -> TimeInterval {
            guard attempt > 1 else { return 0 }
            let steps = attempt - 2
            let raw = firstDelay * pow(multiplier, Double(max(0, steps)))
            return min(maxDelay, raw)
        }

        /// May a step that has just failed its `attempt`-th try be tried again?
        /// Structural failures answer no at ANY attempt number — the bound is
        /// not what protects against them, the classification is.
        func shouldRetry(afterAttempt attempt: Int, kind: StepFailureKind) -> Bool {
            guard kind == .transient else { return false }
            return attempt < maxAttempts
        }
    }

    /// Errors that are plausibly a blip. ALLOWLIST — anything not named here is
    /// structural, because "retried a structural failure three times" is a worse
    /// outcome than "failed honestly on a transient one".
    private static let transientErrorMarkers: [String] = [
        // Connection-level, from the field report and from every rclone backend.
        "connection lost", "connection reset", "connection refused", "connection closed",
        "connection aborted", "broken pipe", "network is unreachable", "no route to host",
        "unexpected eof", "i/o timeout", "tls handshake", "socket",
        // Time-outs. Never a claim about the shape of anything.
        "timeout", "timed out", "deadline exceeded",
        // Provider-side "come back later", including pcloud's 5000.
        "try again", "internal error", "temporarily unavailable", "service unavailable",
        "server error", "too many requests", "rate limit", "slow down", "throttl",
        "429", "500 ", "502", "503", "504",
        // rclone sets modification times AFTER the data is in place, so this one
        // says nothing about whether the move landed. The fresh verification a
        // retry starts with is what decides that — see `reconciliation`.
        "chtimes",
    ]

    /// Failures that must never be retried even if a transient marker also
    /// appears in the text. Checked FIRST, so "Internal error: already exists"
    /// is structural rather than retried three times.
    private static let structuralErrorMarkers: [String] = [
        "already exists", "file exists", "directory not empty", "not empty",
        "permission denied", "access denied", "forbidden", "unauthorized",
        "not authenticated", "invalid credentials", "401", "403",
        "quota", "insufficient storage", "no space left", "over quota",
        "not supported", "unsupported", "can't move", "cannot move",
        "read only", "read-only",
    ]

    /// Classify one error message. Lowercased substring matching, deny pass
    /// first, allowlist second, `structural` by default.
    static func failureKind(forMessage message: String) -> StepFailureKind {
        let text = message.lowercased()
        if structuralErrorMarkers.contains(where: { text.contains($0) }) { return .structural }
        if transientErrorMarkers.contains(where: { text.contains($0) }) { return .transient }
        return .structural
    }

    /// Whether a post-failure Retry may carry on into a repair.
    enum ResumeDecision: Equatable {
        case proceed
        /// Do not repair. The reason is the thing the user needs to read.
        case stop(reason: String)
    }

    /// THE STALE-PLAN PROTECTION, STATED AS A FUNCTION
    /// -----------------------------------------------
    /// The window has never offered a bare Repair button after a failure,
    /// because the plans on screen describe the destination as it was BEFORE the
    /// attempt and part of it has since moved. Retry does not weaken that rule —
    /// it re-reads first, and this decides whether what came back is something a
    /// repair may run on at all.
    ///
    /// `freshPlan` is, by construction at the only call site, a plan built by the
    /// read that has just finished; there is no path through which a plan from
    /// before the failure reaches this function. What is left to decide is the
    /// part that is a judgement rather than a sequencing fact:
    ///
    ///   * a read the user cancelled is a partial picture and a Cancel is not an
    ///     instruction to start moving folders;
    ///   * a destination that is no longer a candidate is not something to
    ///     silently skip past into repairing OTHER destinations;
    ///   * and a REFUSAL is the whole point of re-checking. If the fresh read
    ///     refuses this destination — a collision that has appeared, a sync that
    ///     started, a tree the journal now contradicts — the repair stops there
    ///     and shows it. Continuing past a refusal would make the re-check
    ///     ceremonial.
    static func resumeAfterFailure(
        destinationName: String,
        readCompleted: Bool,
        freshPlan: Plan?,
        preflightRefusals: [Refusal]
    ) -> ResumeDecision {
        guard readCompleted else {
            return .stop(reason: "the re-read of your destinations was cancelled, so nothing was repaired. Nothing was changed anywhere.")
        }
        guard let freshPlan else {
            return .stop(reason: "‘\(destinationName)’ is no longer one of the destinations this window can act on, so the repair was not continued. Nothing was changed.")
        }
        if freshPlan.alreadyReshaped {
            return .stop(reason: "‘\(destinationName)’ was re-read and is already in the merged layout. There is nothing left to repair.")
        }
        let refusals = freshPlan.refusals + preflightRefusals
        if let first = refusals.first {
            return .stop(reason: "‘\(destinationName)’ was re-read and refused: \(first.explanation)")
        }
        guard freshPlan.willRun else {
            return .stop(reason: "‘\(destinationName)’ was re-read and has no outstanding work. Nothing was changed.")
        }
        return .proceed
    }

    /// One step, tried up to `policy.maxAttempts` times, re-observing before
    /// every repeat.
    ///
    /// Generic over its effects for the same reason `BoundedProbeSweep` is: the
    /// part that can be wrong in a way nobody notices is the POLICY — what gets
    /// retried, what does not, when it stops, and whether a second attempt can
    /// ever repeat work the first one actually completed. All of that is decided
    /// here and can be driven from a test with no remote, no network, and no Go
    /// library. The runner supplies four closures that touch rclone and nothing
    /// else.
    struct RetryingStep {
        enum Outcome: Equatable {
            /// The step is done. `reconciled` is true when a fresh look found it
            /// already complete rather than this run performing it — which is
            /// the case that must never turn into a second move.
            case succeeded(attempts: Int, reconciled: Bool)
            /// Gave up: structural from the start, or transient and out of
            /// attempts.
            case failed(reason: String, attempts: Int)
            /// A fresh look found a state where repeating could produce two
            /// copies. Structurally unsafe; the caller words the failure.
            case ambiguous(attempts: Int)
            /// The wait between attempts was cut short. Nothing was repeated.
            case cancelled(reason: String, attempts: Int)
        }

        var policy: StepRetryPolicy
        /// Which kind of step this is, so `reconciliation` can judge what a
        /// given observation means for it.
        var kind: Operation.Kind
        /// Do the work AND prove it, as one unit. A throw is a failed attempt.
        var performAndVerify: @MainActor () async throws -> Void
        /// Observe the step's effect from scratch. A throw means the look itself
        /// failed — never "there is nothing there".
        var observe: @MainActor () async throws -> VerificationOutcome
        /// Is this error worth another attempt? Injected because "a
        /// `ReshapeError` is structural by type" is the runner's knowledge, not
        /// this type's.
        var classify: @MainActor (Error) -> StepFailureKind
        /// Wait `seconds` before the given attempt. False means the wait was cut
        /// short and retrying must stop.
        var wait: @MainActor (_ seconds: TimeInterval, _ beforeAttempt: Int) async -> Bool
        /// Called as each attempt begins, with the previous failure once there
        /// is one. This is what the progress card renders.
        var announce: @MainActor (_ attempt: Int, _ maxAttempts: Int, _ previousFailure: String?) -> Void

        @MainActor
        func run() async -> Outcome {
            var attempt = 0
            var lastReason = "the step did not complete"

            while attempt < policy.maxAttempts {
                attempt += 1
                announce(attempt, policy.maxAttempts, attempt > 1 ? lastReason : nil)

                // EVERY REPEAT RE-OBSERVES FIRST. Attempt 2 never resumes
                // attempt 1: it looks at the destination and only repeats the
                // operation if that fresh look says nothing landed.
                if attempt > 1 {
                    let outcome: VerificationOutcome
                    do {
                        outcome = try await observe()
                    } catch {
                        // Could not look. That is itself a transient condition —
                        // and it is emphatically not permission to repeat.
                        lastReason = error.localizedDescription
                        guard policy.shouldRetry(afterAttempt: attempt, kind: .transient) else {
                            return .failed(reason: lastReason, attempts: attempt)
                        }
                        guard await wait(policy.delay(beforeAttempt: attempt + 1), attempt + 1) else {
                            return .cancelled(reason: lastReason, attempts: attempt)
                        }
                        continue
                    }
                    switch reconciliation(for: kind, outcome: outcome) {
                    case .done:
                        return .succeeded(attempts: attempt, reconciled: true)
                    case .ambiguous:
                        return .ambiguous(attempts: attempt)
                    case .repeatable:
                        break
                    }
                }

                do {
                    try await performAndVerify()
                    return .succeeded(attempts: attempt, reconciled: false)
                } catch {
                    lastReason = error.localizedDescription
                    guard policy.shouldRetry(afterAttempt: attempt, kind: classify(error)) else {
                        return .failed(reason: lastReason, attempts: attempt)
                    }
                    guard await wait(policy.delay(beforeAttempt: attempt + 1), attempt + 1) else {
                        return .cancelled(reason: lastReason, attempts: attempt)
                    }
                }
            }

            // Reachable only if `maxAttempts` is exhausted by the observe path.
            return .failed(reason: lastReason, attempts: attempt)
        }
    }

    // MARK: - Failure (pure)
    //
    //  A HALF-RESHAPED DESTINATION IS THE DANGEROUS STATE, SO SAY SO
    //  --------------------------------------------------------------
    //  Everything up to the failing step is finished and verified; the failing
    //  step is either untouched or already at its target and unverified;
    //  nothing after it was started. That is a describable state, and the
    //  existing resume logic — which is re-observation, not bookkeeping —
    //  turns it back into a plan. So the primary remedy is always "run it
    //  again": it will emit only the work that remains, and it cannot repeat
    //  work already done. The manual instructions exist for the case where
    //  running it again refuses.

    /// Everything the failure card needs, built once so the window renders it
    /// rather than composing prose out of an error string.
    struct RepairFailure: Equatable {
        var destinationKey: String
        var destinationName: String
        /// The step in the user's terms — "Moving Documents".
        var stepDescription: String
        var stepNumber: Int
        var stepCount: Int
        /// What rclone or the verification actually said.
        var reason: String
        /// Where the destination now stands, stated as fact.
        var state: [String]
        /// Ordered, numbered, and the first one is the one to try.
        var remedies: [String]

        var headline: String {
            "\(destinationName) stopped at step \(stepNumber) of \(stepCount): \(stepDescription)"
        }
    }

    /// - Parameters:
    ///   - sourcePath / targetPath: of the step that failed, so the manual
    ///     instructions can name the two paths to look at rather than telling
    ///     the user to go and find them.
    ///   - completedSteps: steps finished AND verified before this one.
    ///   - attempts: how many times this step was tried before it was given up
    ///     on. Stated when it is more than one, because "it failed" and "it
    ///     failed three times over eight seconds" are different facts and the
    ///     second one tells the user the blip was not a blip.
    static func repairFailure(
        destinationKey: String,
        destinationName: String,
        stepDescription: String,
        stepNumber: Int,
        stepCount: Int,
        completedSteps: Int,
        sourcePath: String,
        targetPath: String?,
        reason: String,
        pausedSyncNames: [String],
        attempts: Int = 1,
        partialItemsMoved: Int = 0
    ) -> RepairFailure {
        var state: [String] = []
        // "Nothing has been moved" is still exactly right when nothing HAS —
        // and a test holds that line, correctly. What changed is that it is no
        // longer the only way a failure can arrive at step zero.
        state.append(completedSteps == 0 && partialItemsMoved == 0
            ? "Nothing at this destination has been moved."
            : completedSteps == 0
            ? "No step at this destination finished."
            : "The first \(completedSteps) step\(completedSteps == 1 ? "" : "s") finished and \(completedSteps == 1 ? "was" : "were") checked at the destination.")
        // A step is no longer all-or-nothing. A folder merged item by item can
        // stop half way, and saying "nothing has been moved" when thousands of
        // files have is the single most dangerous sentence this screen could
        // print: it invites the user to go looking in the wrong place, or to
        // "clean up" a destination that is mid-move.
        if partialItemsMoved > 0 {
            state.append("The step that failed had already moved \(partialItemsMoved.formatted()) item\(partialItemsMoved == 1 ? "" : "s") into the new location before it stopped. Those are moved and stay moved; the rest are still at the old path. Retry continues from there and will not move anything twice.")
        }
        if let targetPath {
            state.append("The step that failed moves ‘\(sourcePath)’ to ‘\(targetPath)’. One of the two holds the folder; nothing was deleted, so the data is at one of those paths.")
        } else {
            state.append("The step that failed acts on ‘\(sourcePath)’. Nothing was deleted.")
        }
        if attempts > 1 {
            state.append("That step was tried \(attempts) times, a few seconds apart, and failed every time — this was not a momentary blip.")
        }
        state.append("No later step, and no later destination, was started.")
        if !pausedSyncNames.isEmpty {
            state.append("\(pausedSyncNames.joined(separator: " and ")) \(pausedSyncNames.count == 1 ? "is" : "are") switched off and will stay off.")
        }

        var remedies: [String] = []
        remedies.append("Press ‘Retry’. It re-reads the destination as it is NOW and then carries on in one press, so the repair plans only the work that is still outstanding and cannot repeat a step that already finished. This fixes most interruptions — a dropped connection, a provider rate limit, a Mac that went to sleep. (‘Check again’ does the reading half on its own if you would rather look before continuing.)")
        remedies.append("If that re-read refuses this destination, Retry stops there and shows you the reason instead of continuing. The reason it gives is the thing to fix. Deal with it, and check again.")
        if let targetPath {
            remedies.append("To finish this one step by hand: in your storage provider, check whether ‘\(targetPath)’ exists. If it does and ‘\(sourcePath)’ is gone, the move is done and pressing Repair will carry on from there. If BOTH exist, you have two copies — compare them and remove the one at ‘\(sourcePath)’ only once you are certain the copy at ‘\(targetPath)’ is complete. Enter Space will not choose between two copies for you.")
        }
        remedies.append("Do not switch the app-data backup back on until Repair reports a clean run. Switching it on re-creates the ‘\(appsFolderName)’ folder the repair is removing and re-uploads into the layout it is moving out of.")
        remedies.append("Nothing here has to be undone. The destination is in a valid intermediate state and every file is at a path this app can still find.")

        return RepairFailure(
            destinationKey: destinationKey,
            destinationName: destinationName,
            stepDescription: stepDescription,
            stepNumber: stepNumber,
            stepCount: stepCount,
            reason: reason,
            state: state,
            remedies: remedies
        )
    }

    // MARK: - Helpers

    static func destinationKey(remote: String?, path: String) -> String {
        "\(remote ?? "local"):\(normalizedPath(path))"
    }

    static func destinationKey(for sync: ScheduledSync) -> String {
        destinationKey(remote: sync.destinationRemote, path: sync.destinationPath)
    }

    /// Trims slashes and NOTHING else. Must stay byte-identical to
    /// `ICloudBackupMigration.destinationKey`'s normalisation — the reshape's
    /// completed-destination set is looked up by that key, and a normalisation
    /// that disagreed would silently read as "never reshaped".
    static func normalizedPath(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// rclone paths are root-relative; a destination AT the remote root must
    /// not gain a leading slash, which would be a different path.
    static func joined(_ base: String, _ component: String) -> String {
        let trimmedBase = normalizedPath(base)
        return trimmedBase.isEmpty ? component : "\(trimmedBase)/\(component)"
    }

    static func isReservedDestinationChild(_ name: String) -> Bool {
        reservedRole(name) != .content
    }

    static func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }

    /// Short, stable digest for plan fingerprints. Not a security primitive —
    /// it exists so a plan that changed between being rendered and being
    /// approved cannot be executed under the old approval.
    static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in Array(text.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

// MARK: - Journal storage

/// Where in-flight reshape journals live.
///
/// App Group `UserDefaults`, same as every other durable-but-small record in
/// this app. Written after EVERY verified operation rather than at the end:
/// a journal that is only saved on success records nothing about the run that
/// actually needed it.
enum ICloudReshapeJournalStore {

    /// Versioned in the name so a future reshape with different operation ids
    /// cannot be misread as a resume of this one.
    static let storageKey = "ICloudDestinationReshapeJournalsV1"

    /// Destinations whose reshape completed and was verified. This is the set
    /// `ICloudBackupMigration` consults to allow a collapse that would
    /// otherwise be refused as `destinationAlreadySeeded`, so it must only
    /// ever gain a key after the tree has actually been observed in the
    /// unified shape.
    static let reshapedKeysStorageKey = "ICloudDestinationReshapeCompletedV1"

    static func all(defaults: UserDefaults = .appGroup) -> [String: ICloudDestinationReshape.Journal] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: ICloudDestinationReshape.Journal].self, from: data)
        else { return [:] }
        return decoded
    }

    static func journal(for key: String, defaults: UserDefaults = .appGroup) -> ICloudDestinationReshape.Journal? {
        all(defaults: defaults)[key]
    }

    static func save(_ journal: ICloudDestinationReshape.Journal, defaults: UserDefaults = .appGroup) {
        var journals = all(defaults: defaults)
        journals[journal.destinationKey] = journal
        guard let data = try? JSONEncoder().encode(journals) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// Destinations already reshaped, as `ICloudBackupMigration` wants them.
    static func completedKeys(defaults: UserDefaults = .appGroup) -> Set<String> {
        Set(defaults.stringArray(forKey: reshapedKeysStorageKey) ?? [])
    }

    static func markCompleted(_ key: String, defaults: UserDefaults = .appGroup) {
        var keys = completedKeys(defaults: defaults)
        guard keys.insert(key).inserted else { return }
        defaults.set(Array(keys).sorted(), forKey: reshapedKeysStorageKey)
    }
}

// MARK: - Executor

#if os(macOS)

/// Probes destinations, renders plans, and — only after the user has confirmed
/// the exact plan they were shown — carries them out.
///
/// Nothing here decides anything. Every decision is `ICloudDestinationReshape`'s
/// pure `plan`/`preflight`; this type's whole job is to supply honest
/// observations, execute the returned operations in the returned order, verify
/// each one, and stop the moment something doesn't match.
///
/// THE THREE THINGS THAT MUST NOT BE REFACTORED APART
/// --------------------------------------------------
///  1. `confirmedFingerprints` — `execute` refuses any plan whose fingerprint
///     the user did not approve. A plan re-probed between rendering and
///     pressing the button is a DIFFERENT plan and needs its own approval.
///  2. The pause. Both syncs of the pair are disabled before the first move and
///     the companion is never re-enabled: if the collapse fails, re-enabling it
///     would re-create `<dest>/Apps` and re-upload every container into the
///     shape we just moved out of.
///  3. Verify-then-continue. A move is only recorded once its target has been
///     listed and its source has been listed as gone. Nothing is deleted on
///     the strength of an operation "not returning an error".
@MainActor
final class ICloudReshapeRunner: ObservableObject {

    static let shared = ICloudReshapeRunner()

    enum Phase: Equatable {
        case idle
        case probing
        case ready
        case running(destinationKey: String, operationID: String)
        case finished
        /// Carries the whole failure rather than a sentence, so the window can
        /// say which destination, which step, what state it is in and what to
        /// do — see `ICloudDestinationReshape.RepairFailure`.
        case failed(ICloudDestinationReshape.RepairFailure)
    }

    /// One destination as the UI sees it: the pure plan, plus the two things
    /// the plan cannot know (configuration preflight, history consequence).
    struct Candidate: Identifiable, Equatable {
        var id: String { plan.destinationKey }
        var plan: ICloudDestinationReshape.Plan
        var preflightRefusals: [ICloudDestinationReshape.Refusal]
        var historyLines: [String]
        var primaryName: String
        var companionName: String

        var blocked: Bool { !plan.refusals.isEmpty || !preflightRefusals.isEmpty }
        var willRun: Bool { !blocked && plan.willRun }
        var allRefusals: [ICloudDestinationReshape.Refusal] { plan.refusals + preflightRefusals }

        /// This destination has moves whose contents nobody has walked yet.
        var hasUnmeasuredMoves: Bool { willRun && plan.unmeasuredMoveCount > 0 }
        /// …and on this backend that unmeasured total is the PRICE the user is
        /// agreeing to. INFORMATION, not a gate: it used to withhold the
        /// confirmation tick until a full recursive walk had run, which made
        /// the repair unavailable behind minutes of listing that changed none
        /// of the moves. The warning is still shown, prominently, in words.
        var costIsUnmeasured: Bool { willRun && plan.costIsUnmeasured }

        /// One line for the default view.
        var summaryLine: String {
            ICloudDestinationReshape.summaryLine(for: plan, name: primaryName)
        }

        /// One line for a destination that will be skipped.
        var skipLine: String {
            ICloudDestinationReshape.skipLine(for: primaryName, refusals: allRefusals)
        }

        /// The single line the window shows, whichever list this destination is
        /// in. An already-merged destination is skipped for a happy reason and
        /// must not be described as a refusal.
        var displayLine: String {
            (willRun || plan.alreadyReshaped) ? summaryLine : skipLine
        }
    }

    /// What the probe is doing to ONE destination, so the window can show a row
    /// per destination filling in rather than a single global spinner. The user
    /// with five destinations should be able to see WHICH one is slow, and read
    /// the first plan while the fifth is still being read.
    enum ProbeStage: Equatable {
        /// Not started. The probe is strictly sequential (see `probe()`), so
        /// everything after the current row is waiting on it.
        case waiting
        /// In line for the shared serial Go queue, which some other rclone
        /// operation is holding. NOTHING has been asked of the destination
        /// yet, which is why this is not `readingTopLevel`: showing "reading"
        /// during a queue wait is what made a wait look like a stall on the
        /// destination's part.
        case queuedBehind(String?)
        /// Listing the children of `<dest>`.
        case readingTopLevel
        /// Listing the children of `<dest>/Apps`.
        case readingAppsFolder
        case planned
        /// The user pressed Cancel before this one was reached — or while it
        /// was being read; see `cancel()`.
        case cancelled
        /// No `<primary, companion>` pair, so there was nothing to read.
        case skipped
        /// A listing did not answer inside its bound. The destination is
        /// refused as unreadable and the sweep moved on.
        case timedOut
        /// Never asked, because an earlier listing is still holding the one
        /// queue every rclone call shares — or the dry run ran out of time.
        case notAttempted
    }

    struct ProbeRow: Identifiable, Equatable {
        var id: String { destinationKey }
        var destinationKey: String
        /// What the USER called this backup — the primary sync's name. This is
        /// the row's headline; `destinationKey` is an rclone fs string and is
        /// nobody's idea of how they identify their own backup.
        var syncName: String
        /// The remote's name with any `__device_<uuid>__` prefix stripped.
        var remoteLabel: String
        /// Remote-relative destination path.
        var destinationPath: String
        /// This remote is a folder on ANOTHER Mac of the user's, which is the
        /// family of destination that is legitimately offline for long
        /// stretches. Shown, never used to skip anything.
        var onAnotherDevice: Bool = false
        var stage: ProbeStage = .waiting
        /// Directory entries read so far for this destination, across both
        /// listings. Honest granularity: a one-level listing arrives whole, so
        /// this steps twice per destination rather than counting continuously.
        var entriesRead: Int = 0

        /// Active means "this destination is the one the sweep is on" —
        /// waiting in line for the shared queue counts, because the sweep is
        /// not going to move past it until that wait ends.
        var isActive: Bool {
            if case .queuedBehind = stage { return true }
            return stage == .readingTopLevel || stage == .readingAppsFolder
        }
        var isFinished: Bool {
            switch stage {
            case .planned, .skipped, .timedOut, .notAttempted, .cancelled: return true
            case .waiting, .readingTopLevel, .readingAppsFolder, .queuedBehind: return false
            }
        }
    }

    /// Progress of an opt-in size measurement, which walks one subtree per move.
    struct SizingProgress: Equatable {
        var destinationKey: String
        var completedMoves: Int
        var totalMoves: Int
        /// The subtree currently being walked, so a huge one is identifiable
        /// rather than just slow.
        var currentPath: String
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var log: [String] = []
    /// Fingerprints the user has explicitly approved, keyed by destination.
    @Published private(set) var confirmedFingerprints: [String: String] = [:]
    @Published private(set) var lastProbedAt: Date?
    /// One row per candidate destination, published BEFORE any listing runs so
    /// the whole queue is visible from the first frame.
    /// Parsed remotes, supplied by the view from its RcloneManager environment.
    ///
    /// The backend type cannot be read reliably from the config TEXT: a
    /// password-protected rclone.conf is an encrypted blob on disk, so every
    /// backend resolved to "" and every destination was refused as if it could
    /// not do server-side moves. RcloneManager has already-parsed remotes, so
    /// it answers when the raw text cannot.
    var knownRemotes: [Remote] = []

    @Published private(set) var probeRows: [ProbeRow] = []
    @Published private(set) var sizing: SizingProgress?
    /// Did the LAST completed read stop early because the user cancelled it?
    /// A cancelled read produced a partial picture, and nothing may continue
    /// into a repair on the strength of one — see `retryAfterFailure`.
    @Published private(set) var lastProbeWasCancelled = false

    /// Determinate progress across the WHOLE repair — every destination, every
    /// step — published from the first step to the last so the window never has
    /// to show an indeterminate spinner over work whose length is known.
    @Published private(set) var repairProgress: ICloudDestinationReshape.RepairProgress?
    /// The destinations one press of Repair committed to, and their step
    /// counts. Set before the first operation runs.
    @Published private(set) var repairSchedule: ICloudDestinationReshape.RepairSchedule?

    /// Cap on a RECURSIVE listing — only the opt-in size measurement uses one
    /// now, one subtree at a time. A subtree bigger than this is reported as
    /// unmeasured rather than as a wrong number.
    private static let listingEntryCap = 1_000_000

    /// `DirectRcloneInterface.listFiles` asks the Go library for this many
    /// entries per directory. A listing that comes back at exactly the cap is
    /// indistinguishable from a truncated one, so it is treated as incomplete.
    /// Mirrors the constant inside `performDirectListOperation`; if that ever
    /// changes, a listing at the real cap would simply stop being caught here,
    /// which is why it is checked with `>=` rather than `==`.
    private static let directoryListingCap = 10_000

    /// How long ONE directory listing of the dry run may take before the
    /// destination is refused as unreadable and the sweep moves on.
    ///
    /// Generous on purpose: a top level with ten thousand entries on a slow
    /// provider is a real listing doing real work, and calling it dead would be
    /// a false accusation about somebody's backup. What this bound is for is
    /// the other case — a folder on a volume that is not there, where the call
    /// does not return at all. Two listings per destination, so a single
    /// unreachable destination costs at most 90 seconds, once (see
    /// `waitForGoQueueToDrain`: the ones behind it are not even asked).
    private var listingTimeout: TimeInterval { timing.listingTimeout }

    /// How long to wait for our TURN on the shared serial Go queue before
    /// giving up on this dry run and saying, truthfully, that something else
    /// had it the whole time.
    ///
    /// Separate from `listingTimeout` because it measures a different thing:
    /// this is the app's own contention, not the destination's health, and a
    /// destination must never be judged by it.
    ///
    /// LONG ON PURPOSE. A backup run enumerating a large destination holds the
    /// queue for many minutes, and on this machine one starts at launch — so a
    /// short budget meant the check lost every race and the feature was, in
    /// practice, unusable. Nothing here is urgent: the window is not blocking
    /// anything, Cancel works at any moment, and the wait is narrated. Waiting
    /// beats refusing a destination we could simply have read a minute later.
    private var queueWaitBudget: TimeInterval { timing.queueWaitBudget }

    /// How often to re-narrate a long queue wait, so it reads as progress
    /// rather than as a hang.
    private var queueWaitNarrationInterval: TimeInterval { timing.queueWaitNarrationInterval }

    /// File moves kept in flight during a folder merge.
    ///
    /// Deliberately BELOW `DirectRcloneInterface`'s lane ceiling, so the
    /// listings this walk also needs are never stuck behind a wall of moves,
    /// and so no thread ever blocks on that semaphore.
    ///
    /// These moves are round trips, not transfers — at 8 the measured rate was
    /// 779 KB/s on a destination doing ~146 KB files, which is five files a
    /// second and almost entirely waiting. Concurrency is the only lever that
    /// moves that number.
    private static let parallelMoves = 24

    /// Attempts allowed for ONE file inside a folder merge before it is
    /// allowed to fail the whole step. The step has its own retry on top of
    /// this; this exists so a single file never gets that far.
    ///
    /// `nonisolated` because it is read inside the task group's child tasks,
    /// which do not run on the main actor.
    nonisolated static let perFileAttempts = 3

    /// After a listing blows its bound, how long to wait for the abandoned Go
    /// call to come back before declaring the shared serial queue WEDGED.
    ///
    /// This is the difference between "slow" and "stopped", and it has to be
    /// measured rather than assumed: abandoning the Swift continuation does not
    /// abandon the Go call, so if it does come back a moment later the queue is
    /// free and every remaining destination can be read normally.
    private var queueDrainGrace: TimeInterval { timing.queueDrainGrace }

    /// Total wall-clock budget for one dry run. A backstop, not the main
    /// mechanism — with the per-listing bound and the wedged-queue rule the
    /// sweep already terminates. This exists so that "five destinations each
    /// answering just inside the bound" cannot add up to an unbounded wait
    /// either.
    private var probeBudget: TimeInterval { timing.probeBudget }

    private var isBusy = false
    /// Set by `cancel()`, read at every await boundary of the probe and the
    /// size measurement. Neither one mutates a remote, so stopping between two
    /// listings is always safe.
    private var cancelRequested = false

    /// Listings whose Go call has been issued and may not have come back.
    ///
    /// This is the ONLY honest account of whether the shared serial queue is
    /// free. It survives across dry runs deliberately: a call abandoned by a
    /// timeout or a Cancel in one run is still occupying the queue in the next
    /// one, and starting that next run as if the queue were free would produce
    /// a second false timeout on a healthy destination.
    private var outstandingListings: [PendingListing] = []

    /// What held the shared Go queue the last time a listing never got its
    /// turn, if anything. Cleared at the start of each dry run so a stale
    /// occupant cannot explain away a later, genuinely different failure.
    private var queueOccupantAtLastWait: String?

    /// Seconds this dry run has spent waiting in line for the shared Go queue.
    /// Added to the run's deadline so contention cannot exhaust a budget that
    /// exists to bound OUR work.
    private var queueWaitAccrued: TimeInterval = 0

    /// Interior progress for the step running right now, accumulated across
    /// EVERY level of `moveFolder`'s recursion.
    ///
    /// These are step-scoped, not level-scoped, and that is the whole point.
    /// The first version kept one slot and let each recursion level write its
    /// own child count into it, so the bar restarted at every directory it
    /// descended into — "0 of 36", then "0 of 16", then "0 of 10" — and jumped
    /// backwards on the way out. One bar cannot mean a different thing every
    /// second; a bar that resets is worse than no bar, because it destroys the
    /// one property progress has to have.
    private var interiorMoved = 0
    private var interiorDiscovered = 0
    /// Bytes relocated, and bytes seen in listings, for the current step.
    private var interiorBytesMoved: Int64 = 0
    private var interiorBytesKnown: Int64 = 0
    /// Seconds rclone expects the job still needs, when it can say.
    private var interiorETA: Double?
    /// Errors rclone has counted — mostly ghosts on this destination, but the
    /// user should see them rather than have them hidden.
    private var interiorErrors = 0

    /// The backend of the destination being repaired right now. Concurrency has
    /// to be chosen per backend — see `syncMoveConcurrency`.
    private var currentBackendType = ""

    /// How hard to push a given backend during a move.
    ///
    /// SSH IS NOT S3, AND TREATING IT LIKE S3 GETS YOU BANNED.
    ///
    /// Object stores are HTTP: every operation is an independent request, the
    /// server is built for thousands of them, and 32 in flight is unremarkable.
    /// An sftp remote is the opposite — every transfer and every check is a
    /// CHANNEL on an SSH connection, and OpenSSH ships `MaxSessions 10` and
    /// `MaxStartups 10:30:100`. Ask for 32 transfers and 64 checkers and the
    /// daemon starts refusing connections; keep asking and fail2ban reads the
    /// pattern as an attack and bans the address.
    ///
    /// Reported exactly that way — "enter space is causing the sftp daemon on
    /// my nas to block it… it gets denied access after a while" — and the
    /// numbers were mine, set when the only destination in front of me was an
    /// object store.
    ///
    /// So sftp gets values that sit under the stock limits with room to spare,
    /// and everything else keeps the wide ones.
    nonisolated static func syncMoveConcurrency(for backendType: String)
        -> (transfers: Int, checkers: Int) {
        switch backendType.lowercased() {
        case "sftp", "ftp":
            // 4 + 4 = 8 channels at peak, under OpenSSH's default MaxSessions
            // of 10, leaving headroom for the user's own shell.
            return (4, 4)
        case "webdav", "http", "nextcloud", "owncloud":
            // Usually one modest server rather than a fleet.
            return (8, 16)
        default:
            return (32, 64)
        }
    }

    /// Rolling samples of (time, bytesMoved) for the live rate. A rate
    /// averaged over the whole step goes flat and stops reflecting what is
    /// happening now, which is the one thing a live figure is for; a rate from
    /// the last two updates jitters uselessly. A short window is both.
    private var interiorRateSamples: [(at: Date, bytes: Int64)] = []
    private static let rateWindow: TimeInterval = 20

    /// Republishes while a step is running so the rate keeps telling the
    /// truth between moves. Without it a single large file freezes the last
    /// computed figure on screen for as long as it takes — a stale number
    /// presented as a live one, which is worse than no number.
    private var interiorTicker: Task<Void, Never>?

    /// Everything outside the runner — rclone, the RC server, the sync list,
    /// the journal's defaults. Live in production; a fake in tests. See
    /// `ICloudReshapeEnvironment`.
    let environment: any ICloudReshapeEnvironment
    /// Every wait and bound the runner uses, so a test can run the executor
    /// with zero-length waits. Production is `Timing.live`, which carries the
    /// values documented on each property above.
    let timing: Timing

    struct Timing {
        var listingTimeout: TimeInterval = 45
        var queueWaitBudget: TimeInterval = 15 * 60
        var queueWaitNarrationInterval: TimeInterval = 45
        /// Poll interval while waiting for a queue turn or a queue drain.
        var queuePoll: TimeInterval = 0.25
        var queueDrainGrace: TimeInterval = 8
        var probeBudget: TimeInterval = 240
        /// Between `job/status` polls of an RC `sync/move` job.
        var syncMovePoll: TimeInterval = 1
        /// Before re-listing a folder whose stragglers were just swept.
        var sweepSettle: TimeInterval = 2
        /// Between looks for a just-created (possibly invisible) empty folder.
        var createVisibilityRetry: TimeInterval = 1
        /// First per-file backoff inside a merge; doubles per attempt.
        var perFileBackoff: TimeInterval = 0.5
        /// How often a running step republishes its live rate.
        var interiorTick: TimeInterval = 1
        var stepRetryPolicy = ICloudDestinationReshape.StepRetryPolicy.standard

        static let live = Timing()
    }

    private convenience init() {
        self.init(environment: LiveICloudReshapeEnvironment(), timing: .live)
    }

    init(environment: any ICloudReshapeEnvironment, timing: Timing = .live) {
        self.environment = environment
        self.timing = timing
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(max(0, seconds) * 1_000_000_000)
    }

    // MARK: The bound on one listing

    /// What one BOUNDED listing did.
    enum BoundedListing {
        case files([DirectRemoteFile])
        case failed(message: String)
        /// The bound expired. The Go call is still running.
        case timedOut
        /// Our turn never came: some other rclone operation held the shared
        /// serial queue for the whole wait, so this listing was never started
        /// and nothing at all was asked of the destination. NOT evidence about
        /// the destination — the opposite of `timedOut`, which is.
        case neverStarted(occupant: String?, waited: TimeInterval)
        /// The user cancelled while this listing was in flight. Same physical
        /// situation as `timedOut` — the Go call is still running — but a
        /// different thing to say about it.
        case cancelled
    }

    /// One listing that may OUTLIVE the `await` that started it.
    ///
    /// `DirectRcloneInterface.listFiles` has no deadline and no cancellation:
    /// it hands the work to a single serial `goOperationsQueue` and calls into
    /// the Go library synchronously there. Nothing here can interrupt that. So
    /// the bound is a race, and this box is what makes the race honest — it
    /// records whether the Go call EVER came back, which is the only way to
    /// know whether the queue behind it was handed back to the app.
    ///
    /// Main-actor isolated, and every path into it is already on the main
    /// actor: `listFiles` delivers its completion via `DispatchQueue.main`, and
    /// the timer and Cancel both run on the runner.
    @MainActor
    final class PendingListing {
        /// The destination this listing belongs to, for the message the user
        /// reads on every destination that never got asked.
        let label: String
        let path: String
        let startedAt = Date()
        /// True once the Go call returned — successfully or not. THE queue
        /// signal; nothing else in this file may stand in for it.
        private(set) var goCallReturned = false
        /// True once this call's turn on the shared serial queue began. Until
        /// then nothing has been asked of the remote and no elapsed time is
        /// attributable to it.
        private(set) var goCallStarted = false
        /// When our turn began, which is where the destination's own clock
        /// starts. Nil while still queued.
        private(set) var goCallStartedAt: Date?

        private var waiter: CheckedContinuation<BoundedListing, Never>?
        private var earlyOutcome: BoundedListing?
        private var delivered = false

        init(label: String, path: String) {
            self.label = label
            self.path = path
        }

        func attach(_ continuation: CheckedContinuation<BoundedListing, Never>) {
            // A completion that fired synchronously (screenshot mode) beat the
            // attach; resume with what it said rather than waiting forever.
            if let earlyOutcome {
                self.earlyOutcome = nil
                delivered = true
                continuation.resume(returning: earlyOutcome)
                return
            }
            waiter = continuation
        }

        /// Our turn on the queue began. Idempotent, and never after a return.
        func goCallDidStart() {
            guard !goCallStarted, !goCallReturned else { return }
            goCallStarted = true
            goCallStartedAt = Date()
        }

        /// The Go call came back. This — and only this — frees the queue.
        func goCallDidReturn(_ outcome: BoundedListing) {
            goCallReturned = true
            deliver(outcome)
        }

        /// Stop waiting. The Go call is untouched and still owns the queue.
        func abandon(_ outcome: BoundedListing) {
            deliver(outcome)
        }

        private func deliver(_ outcome: BoundedListing) {
            guard !delivered else { return }
            guard let waiter else {
                if earlyOutcome == nil { earlyOutcome = outcome }
                return
            }
            delivered = true
            self.waiter = nil
            waiter.resume(returning: outcome)
        }
    }

    /// A listing bounded from the moment it actually STARTS.
    ///
    /// TWO CLOCKS, BECAUSE THERE ARE TWO THINGS THAT CAN GO SLOWLY
    /// -----------------------------------------------------------
    /// Every rclone call in the app shares one serial queue, so an issued
    /// listing spends an unbounded stretch merely waiting its turn behind
    /// whatever is already running — commonly a backup run enumerating a whole
    /// destination tree, which is minutes of legitimate work.
    ///
    /// A single deadline started at issue time cannot tell those apart, and
    /// this is exactly how the dry run came to report healthy destinations as
    /// unreadable: it timed the QUEUE and blamed the REMOTE, then declared
    /// every destination behind it unread for the same invented reason. The
    /// remote had never been asked anything at all.
    ///
    /// So: the queue wait has its own budget and its own outcome, and
    /// `listingTimeout` — the only bound that is evidence about a destination
    /// — does not begin until `onStart` says our turn came.
    private func boundedList(remote: String, path: String, label: String) async -> BoundedListing {
        // THE OTHER TRANSPORT.
        //
        // This app talks to rclone two independent ways: the in-process Go
        // bridge (one serial queue, everything shares it) and the rclone RC
        // server over HTTP (its own process, its own concurrency). A directory
        // listing is available from both, and they answer the same question.
        //
        // So when the Go queue is already occupied — a backup run enumerating
        // a whole tree, minutes of legitimate work — there is no reason to
        // stand in line for it. Ask the server instead. This is the same
        // observation the user made from the outside: the app can list these
        // remotes perfectly well in its other windows WHILE this one claims it
        // cannot, because those windows are on the transport that isn't busy.
        if let occupant = self.environment.goQueueOccupant {
            note("‘\(occupant.label)’ has been using the shared rclone queue for \(Int(occupant.elapsed))s, so ‘\(label)’ is being read over the rclone server instead — a different connection that does not have to wait for it.")
            let viaServer = await listViaServer(remote: remote, path: path)
            if case .files(let files) = viaServer {
                return .files(files)
            }
            // Say WHY it did not work. A fallback that fails silently is worse
            // than no fallback: the record then shows an attempt and an
            // unexplained refusal, and the next person to look at this — quite
            // possibly me — has to reproduce the whole thing to learn one
            // sentence the app already knew.
            if case .failed(let message) = viaServer {
                note("The rclone server could not read ‘\(label)’ either: \(message)")
            }
            // The server could not answer either — so take a turn on the
            // queue and WAIT for it. Refusing here would mean refusing a
            // destination that is perfectly readable a minute later, which is
            // exactly the false negative this whole change is about.
        }

        outstandingListings.removeAll { $0.goCallReturned }
        let pending = PendingListing(label: label, path: path)
        outstandingListings.append(pending)

        let timer = Task { @MainActor [weak pending] in
            // CLOCK 1 — waiting for the queue. Nothing here is attributable to
            // the destination, so blowing this bound is `.neverStarted`.
            var queuedStageShown = false
            let waitBegan = Date()
            let queueDeadline = waitBegan.addingTimeInterval(self.queueWaitBudget)
            var narratedAt: Date?
            while let waiting = pending, !waiting.goCallStarted, !waiting.goCallReturned {
                if Task.isCancelled { return }
                if Date() >= queueDeadline {
                    waiting.abandon(.neverStarted(occupant: self.environment.goQueueOccupant?.label,
                                                  waited: Date().timeIntervalSince(waitBegan)))
                    return
                }
                // Narrate, and keep narrating: a wait that reports itself once
                // and then goes quiet for ten minutes is indistinguishable from
                // a hang, which is the complaint this window exists to answer.
                let elapsed = Date().timeIntervalSince(waitBegan)
                let due = narratedAt.map { Date().timeIntervalSince($0) >= self.queueWaitNarrationInterval } ?? (elapsed >= 3)
                self.setStage(.queuedBehind(self.environment.goQueueOccupant?.label), for: label)
                queuedStageShown = true
                if due {
                    narratedAt = Date()
                    if let occupant = self.environment.goQueueOccupant {
                        self.note("Still waiting for ‘\(occupant.label)’ to release the shared rclone queue — \(Int(occupant.elapsed))s so far. ‘\(label)’ has not been asked anything yet; it will be read as soon as the queue frees up. Cancel stops the wait at any time.")
                    } else {
                        self.note("Waiting for the shared rclone queue to free up before reading ‘\(label)’.")
                    }
                }
                // Time spent in line is not time spent probing, so it must not
                // consume the dry run's budget — otherwise the backstop meant
                // to bound OUR work ends up cancelling a run that was patiently
                // doing exactly the right thing.
                self.queueWaitAccrued += 0.25
                try? await Task.sleep(nanoseconds: Self.nanoseconds(self.timing.queuePoll))
            }
            guard !Task.isCancelled else { return }
            // Our turn came: put the row back to what it is now actually doing.
            if queuedStageShown { self.setStage(.readingTopLevel, for: label) }
            // CLOCK 2 — our turn came, so from here the destination really is
            // the thing being timed.
            try? await Task.sleep(nanoseconds: Self.nanoseconds(self.listingTimeout))
            guard !Task.isCancelled else { return }
            pending?.abandon(.timedOut)
        }
        defer { timer.cancel() }

        return await withCheckedContinuation { (continuation: CheckedContinuation<BoundedListing, Never>) in
            pending.attach(continuation)
            environment.listFiles(remote: remote, path: path, onStart: {
                MainActor.assumeIsolated { pending.goCallDidStart() }
            }) { result in
                // The listing completes on `DispatchQueue.main` on every path,
                // including the synchronous screenshot-mode one (this runner is
                // main-actor isolated, so its caller is the main thread too).
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let files):
                        pending.goCallDidReturn(.files(files))
                    case .failure(let error):
                        pending.goCallDidReturn(.failed(message: error.localizedDescription))
                    }
                }
            }
        }
    }



    // MARK: - Letting rclone move the folder

    /// rclone's own `sync/move`, run as an async job with its stats polled.
    ///
    /// WHY THIS REPLACED A HAND-ROLLED WALK
    /// ------------------------------------
    /// The previous executor listed each directory, moved each file itself, and
    /// recursed — reimplementing, badly, what `rclone move` already does. Every
    /// failure of the last day came out of that decision: files moved as
    /// folders, already-moved items counted as failures, leftovers that could
    /// not be reconciled, a retry that repeated the wrong operation. None of
    /// those are questions rclone has to be asked.
    ///
    /// It was also slow for a reason that had nothing to do with S3. Twenty-four
    /// concurrent single-file calls each built their own Fs: measured on the
    /// owner's destination, `Bucket "byt" created with ACL ""` 2,518 times and
    /// `s3 provider "idrive" not known` on EVERY call. rclone pays that setup
    /// once and then pipelines transfers and checkers over reused connections.
    ///
    /// Progress gets better rather than worse: `core/stats` scoped to this
    /// job's group reports transfers, bytes, speed and errors from the engine
    /// actually doing the work, instead of being synthesised by the caller.
    ///
    /// Returns false when the RC server cannot take the job at all, so the
    /// caller can fall back to the in-process walk — which still matters,
    /// because the RC server depends on a keychain that is not always readable.
    /// Run `sync/move` until the source is empty, or until a pass stops making
    /// progress.
    ///
    /// One pass is not a promise. rclone moves what it listed, and anything it
    /// could not move — a provider hiccup, a ghost key, a directory it declined
    /// to remove — is still there afterwards. Observed on Fortified:
    /// `…/Documents/scripts` still holding Docker, Privuma and
    /// privuma-share-backups-preserved when the job finished, which was
    /// reported as a failed step even though the next pass would have taken
    /// them.
    ///
    /// So: run it again. Each pass moves what the last one left, which is
    /// exactly the shape rclone is built for. Bounded, and requires progress —
    /// a source that stops shrinking is a real failure and is reported as one
    /// rather than looped on.
    private func moveFolderViaSync(remote: String, source: String, target: String) async -> Bool {
        var previousRemaining = Int.max
        for pass in 0..<Self.syncMovePasses {
            let ok = await runSyncMoveOnce(remote: remote, source: source, target: target)
            if cancelRequested { return false }

            let remaining = (try? await listAllowingMissing(remote: remote, path: source)) ?? []
            // Empty: fall through to remove the folder itself below. Returning
            // here left the husk rclone's `deleteEmptySrcDirs` can leave
            // behind, which `verify` then reported as a failed step.
            if remaining.isEmpty { break }
            if !ok && remaining.count >= previousRemaining {
                // The job failed AND nothing shifted. Another identical pass
                // will do the same thing.
                return false
            }
            if remaining.count >= previousRemaining { break }
            previousRemaining = remaining.count
            if pass < Self.syncMovePasses - 1 {
                note("‘\(source)’ still holds \(remaining.count) item\(remaining.count == 1 ? "" : "s") after that pass — running it again to pick them up.")
            }
        }
        guard ((try? await listAllowingMissing(remote: remote, path: source)) ?? []).isEmpty else {
            return false
        }
        // THE FOLDER ITSELF HAS TO GO, NOT JUST ITS CONTENTS.
        //
        // rclone's `deleteEmptySrcDirs` removes the directories it empties, but
        // the TOP one can survive — and `verify` then finds the source still
        // present and reports "two copies may exist", which is alarming and
        // untrue: the folder is empty and every file is at the destination.
        // Removing it here is the last step of the move, not a separate delete;
        // it only ever runs on a directory that has just been proven empty.
        do {
            try await environment.delete(
                remote: remote, path: source, isDirectory: true)
        } catch {
            guard Self.describesAMissingObject(error) else { return false }
        }
        return true
    }

    /// How many times a folder's move is re-run before its leftovers are
    /// treated as a real failure rather than as work still to do.
    private static let syncMovePasses = 3

    private func runSyncMoveOnce(remote: String, source: String, target: String) async -> Bool {
        // NO `ensureServerRunning()` GATE.
        //
        // It is a single-flight `await` with no deadline: if its probe never
        // completes, every caller waits on the same Task forever. Sampled while
        // the repair sat on "Step 1 of 24" doing nothing at all — no thread
        // executing, no rclone traffic, the task simply suspended. A repair
        // that cannot start is worse than one that fails.
        //
        // The request below carries its own timeout, so an absent server costs
        // one bounded round trip and returns false. That is the same answer the
        // gate was there to produce, without a way to hang.

        let concurrency = Self.syncMoveConcurrency(for: currentBackendType)
        let group = "reshape-\(UUID().uuidString.prefix(8))"
        let trim = CharacterSet(charactersIn: "/")
        let body: [String: Any] = [
            "srcFs": "\(remote):\(source.trimmingCharacters(in: trim))",
            "dstFs": "\(remote):\(target.trimmingCharacters(in: trim))",
            // Leave the source tree tidy: rclone removes the directories it
            // empties, which is exactly the cleanup the walk used to do by hand
            // (and got wrong when a folder deleted itself early).
            "deleteEmptySrcDirs": true,
            "_async": true,
            "_group": group,
            // rclone's defaults are 4 transfers and 8 checkers — tuned for
            // moving BYTES over a link. This moves keys inside one provider,
            // where every operation is a round trip and the link is idle, so
            // the defaults leave it four-deep on a job that is almost entirely
            // latency. The earlier per-file walk was at 24 in flight for the
            // same reason.
            //
            // `UseListR` is `--fast-list`, and on an object store it is the
            // difference between one API call PER DIRECTORY and one call per
            // thousand objects. This tree is tens of thousands of files deep in
            // build directories, so the directory-at-a-time listing is most of
            // the wall clock — and it is why the job appears to do nothing for
            // minutes before anything moves.
            //
            // It replaces `NoTraverse`, which was the wrong tool here. Skipping
            // the destination listing avoids one traversal but then pays a
            // stat per file, which on tens of thousands of files is worse than
            // the traversal it saved. With fast-list the traversal is cheap, so
            // the right answer is to do it properly rather than to skip it.
            //
            // Memory is the trade: fast-list holds the listing. At this scale
            // that is tens of MB, against hours of round trips.
            "_config": [
                "Transfers": concurrency.transfers,
                "Checkers": concurrency.checkers,
                "UseListR": true,
            ],
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: body),
              let started: RcloneJobStarted = await rcRequest(
                "sync/move", json, timeout: 60, as: RcloneJobStarted.self) else {
            return false
        }

        // Poll until the job reports finished. Stats come from the same engine
        // doing the work, so the numbers on screen are measurements rather than
        // the caller's guesses.
        while true {
            try? await Task.sleep(nanoseconds: Self.nanoseconds(timing.syncMovePoll))

            if cancelRequested {
                let stop = try? JSONSerialization.data(withJSONObject: ["jobid": started.jobid])
                _ = await rcRequest("job/stop", stop, timeout: 30, as: Empty.self)
                return false
            }

            if let stats = await rcRequest(
                "core/stats", try? JSONSerialization.data(withJSONObject: ["group": group]),
                timeout: 30, as: RcloneCoreStats.self) {
                interiorMoved = stats.transfers ?? interiorMoved
                interiorBytesMoved = stats.bytes ?? interiorBytesMoved
                // rclone does not know the totals up front when it is not
                // traversing the destination, and it must not be made to look
                // as though it does: a total equal to the count reads as 100%
                // complete on a job that has barely started. Unknown stays
                // unknown, and the UI shows a count instead of a fraction.
                interiorDiscovered = stats.totalTransfers ?? 0
                interiorBytesKnown = stats.totalBytes ?? 0
                interiorETA = stats.eta
                interiorErrors = stats.errors ?? 0
                publishInteriorProgress(rate: stats.speed)
            }

            guard let status = await rcRequest(
                "job/status", try? JSONSerialization.data(withJSONObject: ["jobid": started.jobid]),
                timeout: 30, as: RcloneJobStatus.self) else { continue }
            guard status.finished == true else { continue }

            if status.success == true { return true }

            // A JOB THAT ERRORED IS NOT NECESSARILY A MOVE THAT FAILED.
            //
            // This destination's LIST keeps returning objects that earlier
            // attempts already moved, so rclone lists them, tries to copy them,
            // and gets
            //
            //     CopyObject 404 NoSuchKey: The specified key does not exist.
            //
            // Thousands of those in a run. Every one is a ghost — a file that
            // is already where it belongs — but each counts as an error, so the
            // job ends `success=false` and the step was reported as failed even
            // though everything that actually existed had moved. That is why
            // the item counts climbed run after run and no step ever finished.
            //
            // So ask the destination rather than the job: if the source folder
            // is empty or gone, the move is DONE, whatever the error count says.
            // If it still holds files, the failure is real and is reported.
            // Whether this MATTERS is decided by the caller, which looks at
            // what is actually left and runs another pass if the last one made
            // progress. A job full of ghost errors that nonetheless emptied the
            // folder is a success; one that emptied nothing is not.
            note("rclone's move of ‘\(source)’ reported: \(status.error ?? "errors, with no reason given").")
            return false
        }
    }

    /// One RC call, decoded, with nil for anything that did not work.
    private func rcRequest<T: Decodable>(_ query: String, _ json: Data?,
                                         timeout: TimeInterval, as: T.Type) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let box = ResumeOnceValue<T?>(continuation)
            environment.rcRequest(query, json: json,
                                  timeout: timeout, decodeAs: T.self) { value, error in
                if error != nil { box.resume(nil) } else { box.resume(value) }
            }
            // A completion that never fires must not strand the repair. The
            // request layer has its own timeout and is expected to honour it;
            // this is the backstop for when it does not, because the cost of
            // being wrong about that is a window that says "Repairing…" and
            // never moves again.
            Task {
                try? await Task.sleep(nanoseconds: UInt64((timeout + 10) * 1_000_000_000))
                box.resume(nil)
            }
        }
    }

    private final class ResumeOnceValue<V>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<V, Never>?
        init(_ continuation: CheckedContinuation<V, Never>) { self.continuation = continuation }
        func resume(_ value: V) {
            lock.lock(); let c = continuation; continuation = nil; lock.unlock()
            c?.resume(returning: value)
        }
    }

    struct RcloneJobStarted: Decodable { let jobid: Int }
    struct RcloneJobStatus: Decodable {
        let finished: Bool?
        let success: Bool?
        let error: String?
    }
    struct RcloneCoreStats: Decodable {
        let bytes: Int64?
        let totalBytes: Int64?
        let transfers: Int?
        let totalTransfers: Int?
        let speed: Double?
        let checks: Int?
        let errors: Int?
        let eta: Double?
    }


    /// The backend type for `remoteName`, asked of rclone itself.
    ///
    /// WHY THIS EXISTS RATHER THAN "OPEN THE MAIN WINDOW"
    /// --------------------------------------------------
    /// The type comes from `RcloneManager.remotes`, which is populated by
    /// whichever window happened to call `loadRemotes()` — and this is a Window
    /// of its own, so it can open with that list empty. The config TEXT is no
    /// fallback either: it is an encrypted blob for anyone using a conf
    /// password. The result was a destination refused for "couldn't determine
    /// what kind of storage this uses" and an instruction to go and open
    /// another window, about an sftp remote the app had every means to identify.
    ///
    /// `config/get` answers for one remote, and following `remote =` through
    /// crypt/alias wrappers is the same walk the pure resolvers do.
    private func backendTypeViaServer(_ remoteName: String?) async -> String {
        guard let remoteName, !remoteName.isEmpty else { return "" }
        let passthrough: Set<String> = ["crypt", "alias", "chunker", "compress", "sync"]
        var name = remoteName
        for _ in 0..<8 {
            guard let json = try? JSONSerialization.data(withJSONObject: ["name": name]),
                  let section = await rcRequest("config/get", json, timeout: 30,
                                                as: [String: String].self),
                  let type = section["type"]?.lowercased(), !type.isEmpty else { return "" }
            guard passthrough.contains(type) else { return type }
            guard let wrapped = section["remote"], !wrapped.isEmpty else { return type }
            guard let colon = wrapped.firstIndex(of: ":") else { return "local" }
            let next = String(wrapped[wrapped.startIndex..<colon])
            if next.isEmpty { return "local" }
            name = next
        }
        return ""
    }

    /// Move one FILE using the rclone RC server's `operations/movefile`.
    ///
    /// WHY A SECOND WAY TO DO THE SAME THING
    /// -------------------------------------
    /// The Go binding takes a single `remote:path` string and has to work out
    /// for itself whether that names a file or a directory: it splits the path,
    /// opens an Fs, and asks for an object. When that lookup fails — for
    /// whatever reason, and on a crypt-over-object-store it does — it concludes
    /// the path must be a DIRECTORY and starts walking it. Captured verbatim
    /// while a `.pcm` file failed to move:
    ///
    ///     RenameFile called with src=…/ModuleCache.noindex/…/AVFAudio-….pcm
    ///     Attempting directory move (same remote Stronghold:)
    ///     Moving directory via list+move: …
    ///
    /// That is a file being moved as a folder, and it cannot succeed.
    ///
    /// `operations/movefile` takes srcFs, srcRemote, dstFs and dstRemote as
    /// four separate fields. There is nothing to infer and nothing to get
    /// wrong: the caller has already established this is a file, and the
    /// request says so.
    private func moveFileViaServer(remote: String, source: String, target: String) async throws {
        guard await environment.ensureServerRunning() else {
            throw ReshapeError.malformedOperation("rclone server unavailable for \(source)")
        }
        // SAME SHAPE AS THE CALL THAT WORKS.
        //
        // 10,360 movefile requests, every one answered `object not found`,
        // while the Go bridge moved the same paths successfully. So the paths
        // are right and the REQUEST was wrong, and the one difference between
        // the two is here: `moveServerSide` trims leading and trailing slashes
        // before handing the path over, and this did not. A leading slash makes
        // `/Backup/…` a different remote path from `Backup/…`, and the answer
        // to "is there an object at /Backup/…" is honestly no.
        //
        // Normalisation is deliberately NOT applied. The app's other RC callers
        // precompose, and copying that was the first guess here — but these
        // paths came out of a listing of this very remote and are already in
        // whatever form the backend stores. On a crypt remote the encrypted
        // name derives from the exact bytes, so rewriting them would be a way
        // to invent this same bug on the names where it would actually bite.
        let trim = CharacterSet(charactersIn: "/")
        let body: [String: String] = [
            "srcFs": "\(remote):",
            "srcRemote": source.trimmingCharacters(in: trim),
            "dstFs": "\(remote):",
            "dstRemote": target.trimmingCharacters(in: trim),
        ]
        let json = try JSONSerialization.data(withJSONObject: body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = ResumeOnceVoid(continuation)
            environment.rcRequest("operations/movefile", json: json,
                                  timeout: 120, decodeAs: Empty.self) { _, error in
                if let error { box.resume(throwing: error) } else { box.resume() }
            }
        }
    }

    /// A void continuation resumed exactly once.
    private final class ResumeOnceVoid: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
        func resume() { take()?.resume() }
        func resume(throwing error: Error) { take()?.resume(throwing: error) }
        private func take() -> CheckedContinuation<Void, Error>? {
            lock.lock(); defer { lock.unlock() }
            let c = continuation; continuation = nil; return c
        }
    }

    /// One directory listing over the rclone RC server.
    ///
    /// Used only when the Go bridge's serial queue is busy. Bounded by the RC
    /// request's own timeout, and it cannot wedge anything here: an HTTP
    /// request that never answers is abandoned by URLSession, not by us.
    private func listViaServer(remote: String, path: String) async -> BoundedListing {
        // `operations/list` directly rather than `RemoteFiles.load`, for the
        // timeout: `load` has no deadline, and an unbounded wait here would
        // reproduce the exact complaint this whole change exists to fix — a
        // spinner that never resolves and never explains itself. Listing
        // options must live inside `opt`; rclone ignores them at the top level.
        let opts: [String: Any] = [
            "fs": "\(remote):",
            "remote": path,
            "opt": ["recurse": false, "noModTime": false, "noMimeType": true],
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: opts) else {
            return .failed(message: "could not form the listing request")
        }
        // The server is started on demand, and nothing about opening THIS
        // window starts it. Without this the fallback reported "your device
        // couldn't connect to the server" — true, and useless: the server was
        // not down, it had simply never been asked to run.
        guard await environment.ensureServerRunning() else {
            return .failed(message: "the rclone server is not running and could not be started")
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<BoundedListing, Never>) in
            let box = ResumeOnce(continuation)
            environment.rcRequest(
                "operations/list", json: jsonData,
                timeout: self.listingTimeout, decodeAs: RemoteFiles.self
            ) { decoded, error in
                if let error {
                    box.resume(.failed(message: error.localizedDescription))
                } else {
                    box.resume(.files((decoded?.list ?? []).map {
                        DirectRemoteFile(path: $0.path, name: $0.name, size: $0.size,
                                         modTime: $0.modTime, isDirectory: $0.isDir,
                                         mimeType: $0.mimeType)
                    }))
                }
            }
            // Belt for the request layer's own deadline: a completion that
            // never fires must not hang the dry run.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: Self.nanoseconds(self.listingTimeout + 5))
                box.resume(.failed(message: "the rclone server did not answer within \(Int(self.listingTimeout)) seconds"))
            }
        }
    }

    /// A continuation that can be resumed from either the RC completion or the
    /// deadline, whichever wins, and exactly once.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<BoundedListing, Never>?
        init(_ continuation: CheckedContinuation<BoundedListing, Never>) {
            self.continuation = continuation
        }
        func resume(_ outcome: BoundedListing) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: outcome)
        }
    }

    /// Is the shared serial queue still held by a listing we walked away from?
    ///
    /// Polled rather than assumed, for `queueDrainGrace`, because a call that
    /// answers a moment after its bound has NOT wedged anything and the
    /// destinations behind it deserve to be read properly.
    private func waitForGoQueueToDrain() async -> Bool {
        let deadline = Date().addingTimeInterval(self.queueDrainGrace)
        while true {
            outstandingListings.removeAll { $0.goCallReturned }
            if outstandingListings.isEmpty { return false }
            guard Date() < deadline else { return true }
            try? await Task.sleep(nanoseconds: Self.nanoseconds(self.timing.queuePoll))
        }
    }

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    var isProbing: Bool { phase == .probing }
    var isSizing: Bool { sizing != nil }

    /// Stop the current probe or size measurement — including one that is in
    /// the middle of a listing right now.
    ///
    /// WHAT CANCEL CAN AND CANNOT DO, STATED HONESTLY
    /// ----------------------------------------------
    /// It cannot call back a listing already handed to the Go library: there is
    /// no cancellation in `DirectRcloneInterface`, and a Go call blocked on a
    /// dead mount is not interruptible from Swift at all. What it CAN do is
    /// stop waiting for it, which is the part the user is actually asking for —
    /// a Cancel that only took effect "before the next listing" did nothing
    /// visible at all when the FIRST listing was the wedged one.
    ///
    /// So every in-flight listing is abandoned immediately, the probe unwinds
    /// through its normal cancelled path, and the window becomes usable again.
    /// The abandoned call stays in `outstandingListings` — still counted, still
    /// holding the queue — so the next dry run knows not to pretend the queue
    /// is free.
    ///
    /// Never available during `repairAll` — a reshape in flight is not
    /// cancellable, it is resumable, and that distinction is deliberate.
    func cancel() {
        guard !isRunning else { return }
        cancelRequested = true
        for pending in outstandingListings where !pending.goCallReturned {
            pending.abandon(.cancelled)
        }
    }

    // MARK: Dry run

    /// Observe every candidate destination and build its plan. Reads only —
    /// two directory listings per destination, plus the sync list. Never moves
    /// anything, never writes a journal, and clears every prior confirmation
    /// because the plans the user approved no longer exist.
    ///
    /// STREAMED, AND SEQUENTIAL ON PURPOSE
    /// -----------------------------------
    /// Each destination's card is published the moment its plan exists, so the
    /// first plan is readable while the fifth destination is still being read.
    ///
    /// It is NOT run concurrently, and that is a fact about the layer below
    /// rather than a choice made here: every entry point of
    /// `DirectRcloneInterface` dispatches onto one serial `goOperationsQueue`,
    /// because concurrent access to the Go library is not safe. Five listings
    /// issued at once would queue behind each other exactly as they do now,
    /// finish in the same wall-clock time, and lose the one thing the user
    /// asked for — knowing WHICH destination is the slow one. So the loop stays
    /// sequential and the progress is real.
    ///
    /// SEQUENTIAL IS NOT THE SAME AS UNBOUNDED
    /// ---------------------------------------
    /// It used to be. One unreachable destination — and this user's list
    /// includes `__device_…` remotes that are folders on a Mac, which go dark
    /// whenever a volume is not mounted — held the whole run open forever with
    /// four healthy destinations stuck on "waiting" behind it. Every listing
    /// now has a bound, an expiry is a REFUSAL for that destination rather than
    /// the end of the run, and `BoundedProbeSweep` carries the one rule the
    /// shared Go queue imposes: once a call has been abandoned and has not come
    /// back, the queue is held, and the destinations behind it are recorded as
    /// not read rather than asked and falsely accused. See the sweep's own
    /// header, and `PendingListing` for why the bound cannot be a cancellation.
    func probe() async {
        guard !isBusy else { return }
        isBusy = true
        cancelRequested = false
        defer { isBusy = false; cancelRequested = false }

        phase = .probing
        confirmedFingerprints = [:]
        log = []
        candidates = []
        sizing = nil
        repairProgress = nil
        repairSchedule = nil

        let syncs = environment.scheduledSyncs
        let runningIDs = environment.runningSyncIDs
        let bookmark = environment.homeFolderBookmark
        let config = environment.loadConfig()
        let ownPrefix = environment.ownDevicePrefix

        // Ordered so a destination that is frequently absent is read LAST. It
        // is still read, and it still gets its own row — see `probeOrder`.
        let keys = ICloudDestinationReshape.probeOrder(
            keys: ICloudDestinationReshape.candidateDestinationKeys(in: syncs),
            ownDevicePrefix: ownPrefix
        )

        // Published before the first listing so the whole queue — and its
        // length — is on screen from the first frame.
        probeRows = keys.map { makeRow(for: $0, syncs: syncs, ownDevicePrefix: ownPrefix) }

        // A listing abandoned by a previous run's timeout or Cancel may still
        // own the shared queue. Ask BEFORE issuing anything, or the first
        // destination of this run pays for the last run's wedge.
        // NOTE, DO NOT GATE. This used to set `initiallyBlockedBy` and skip the
        // entire sweep, which turned one wedged listing into a permanently dead
        // feature for the rest of the app session: every later "Check again"
        // refused to ask anything, and the only remedy offered was restarting
        // the app. Worse, the destination that wedged was itself reported as
        // "never read — <itself> is still not answering", which is nonsense on
        // its face and is what made this look broken rather than cautious.
        //
        // The pre-emptive skip was also betting on a stale observation. The
        // wedge that motivated it was the Go bridge blocking on rclone's
        // interactive config-password prompt — since fixed — so an outstanding
        // call from before that fix says nothing about whether the queue is
        // free NOW. Attempting one bounded listing costs at most the per-listing
        // bound and is the only way to actually find out; if the queue really is
        // held, the sweep's own timeout discovers it and reports it against the
        // right destination, with the remaining ones left honestly unread.
        if let held = outstandingListings.first(where: { !$0.goCallReturned }) {
            note("An earlier listing of ‘\(displayName(forKey: held.label, in: syncs))’ never came back. Trying anyway — every rclone request shares one queue, so if it is still held this read will time out and say so.")
        }
        // Entries whose call has since returned are no longer evidence of
        // anything; drop them so they cannot accumulate across sessions.
        outstandingListings.removeAll { $0.goCallReturned }
        queueOccupantAtLastWait = nil
        queueWaitAccrued = 0

        let deadline = Date().addingTimeInterval(self.probeBudget)
        let sweep = ICloudDestinationReshape.BoundedProbeSweep(
            attempt: { [self] key in
                await attemptDestination(key, syncs: syncs, config: config,
                                         runningIDs: runningIDs, bookmark: bookmark)
            },
            queueIsStillHeld: { [self] in await waitForGoQueueToDrain() },
            isCancelled: { [self] in cancelRequested },
            // Extended by whatever this run spent queued: see `queueWaitAccrued`.
            isOutOfTime: { [self] in Date() >= deadline.addingTimeInterval(queueWaitAccrued) },
            skip: { [self] key, reason in
                recordSkip(key, reason: reason, syncs: syncs, config: config,
                           runningIDs: runningIDs, bookmark: bookmark)
            }
        )
        await sweep.run(keys: keys, initiallyBlockedBy: nil)

        // Remembered past the `defer` that clears `cancelRequested`, because
        // `retryAfterFailure` has to know whether the read it just ran was a
        // whole one before it continues into a repair.
        lastProbeWasCancelled = cancelRequested
        if cancelRequested {
            note("Dry run cancelled. \(candidates.count) of \(keys.count) destination\(keys.count == 1 ? "" : "s") were read; nothing was changed anywhere.")
        }
        let timedOut = probeRows.filter { $0.stage == .timedOut }
        let notRead = probeRows.filter { $0.stage == .notAttempted }
        for row in timedOut {
            note("‘\(row.syncName)’ did not answer within \(Int(self.listingTimeout)) seconds and was left unread. Nothing was changed there.")
        }
        if !notRead.isEmpty {
            note("\(notRead.count) destination\(notRead.count == 1 ? " was" : "s were") not read at all — see the reason on each. Nothing was changed anywhere.")
        }
        lastProbedAt = Date()
        phase = .ready
    }

    /// Read and plan ONE destination, updating its row as it goes.
    ///
    /// Returns what the SWEEP needs to know — planned, timed out, or cancelled
    /// — while every detail of what was found goes into the candidate list.
    private func attemptDestination(
        _ key: String,
        syncs: [ScheduledSync],
        config: String,
        runningIDs: Set<UUID>,
        bookmark: Data?
    ) async -> ICloudDestinationReshape.ProbeAttempt {
        guard let pair = ICloudDestinationReshape.pair(in: syncs, destinationKey: key) else {
            // Nothing to read and nothing to plan. `.planned` here means "this
            // destination is dealt with, carry on" — it is not a claim that a
            // plan exists.
            setStage(.skipped, for: key)
            return .planned
        }

        let reading = await probePlan(for: pair.primary, config: config, reportingTo: key)
        // A cancelled read produced no observation, so it produces no card. The
        // sweep marks the row cancelled.
        guard reading.attempt != .cancelled else { return .cancelled }

        appendCandidate(plan: reading.plan, pair: pair, syncs: syncs,
                        runningIDs: runningIDs, bookmark: bookmark)
        setStage(reading.attempt == .timedOut ? .timedOut : .planned, for: key)
        return reading.attempt
    }

    /// A destination that was never asked. It still gets a card, and the card
    /// still says exactly why — an omission would read as "fine".
    private func recordSkip(
        _ key: String,
        reason: ICloudDestinationReshape.ProbeSkipReason,
        syncs: [ScheduledSync],
        config: String,
        runningIDs: Set<UUID>,
        bookmark: Data?
    ) {
        switch reason {
        case .cancelled:
            setStage(.cancelled, for: key)
        case .blocked(let blocker):
            setStage(.notAttempted, for: key)
            appendRefusedCandidate(
                key: key,
                // If the queue was held by something that is not a destination
                // at all — a backup run, typically — then naming the previous
                // destination as the blocker is a false accusation against a
                // remote that was itself never asked anything.
                refusal: queueOccupantAtLastWait.map {
                    ICloudDestinationReshape.listingQueueBusyRefusal(
                        occupant: $0, seconds: Int(self.queueWaitBudget)
                    )
                } ?? ICloudDestinationReshape.listingBlockedRefusal(
                    by: displayName(forKey: blocker, in: syncs)
                ),
                syncs: syncs, config: config, runningIDs: runningIDs, bookmark: bookmark
            )
        case .outOfTime:
            setStage(.notAttempted, for: key)
            appendRefusedCandidate(
                key: key,
                refusal: ICloudDestinationReshape.listingOutOfTimeRefusal(
                    seconds: Int(self.probeBudget)
                ),
                syncs: syncs, config: config, runningIDs: runningIDs, bookmark: bookmark
            )
        }
    }

    private func appendRefusedCandidate(
        key: String,
        refusal: ICloudDestinationReshape.Refusal,
        syncs: [ScheduledSync],
        config: String,
        runningIDs: Set<UUID>,
        bookmark: Data?
    ) {
        guard let pair = ICloudDestinationReshape.pair(in: syncs, destinationKey: key) else { return }
        // Synchronous by necessity — this builds a card for a destination that
        // could not be READ, so there is nothing to plan and the type is only
        // used for wording. The real resolution, including asking rclone, is in
        // `probePlan`.
        let backendType = ICloudDestinationReshape.resolveBackendType(
            remotes: knownRemotes, config: config, remoteName: pair.primary.destinationRemote
        )
        var plan = ICloudDestinationReshape.Plan(
            destinationKey: key,
            remote: pair.primary.destinationRemote,
            destinationPath: ICloudDestinationReshape.normalizedPath(pair.primary.destinationPath),
            backendType: backendType,
            capability: ICloudDestinationReshape.capability(forBackendType: backendType)
        )
        plan.refusals = [refusal]
        appendCandidate(plan: plan, pair: pair, syncs: syncs,
                        runningIDs: runningIDs, bookmark: bookmark)
    }

    /// Appended, not collected: the card appears as soon as it exists.
    private func appendCandidate(
        plan: ICloudDestinationReshape.Plan,
        pair: (primary: ScheduledSync, companion: ScheduledSync),
        syncs: [ScheduledSync],
        runningIDs: Set<UUID>,
        bookmark: Data?
    ) {
        let preflight = ICloudDestinationReshape.preflight(
            syncs: syncs,
            destinationKey: plan.destinationKey,
            runningSyncIDs: runningIDs,
            mobileDocumentsBookmark: bookmark
        )
        candidates.append(Candidate(
            plan: plan,
            preflightRefusals: preflight,
            historyLines: ICloudDestinationReshape.historyConsequence(
                remote: pair.primary.destinationRemote,
                primaryName: pair.primary.name,
                primaryBackupDir: pair.primary.getBackupDirBasePath(),
                companionName: pair.companion.name,
                companionBackupDir: pair.companion.getBackupDirBasePath()
            ),
            primaryName: pair.primary.name,
            companionName: pair.companion.name
        ))
    }

    /// The row the window draws: named the way the USER named the backup, with
    /// the rclone fs string demoted to detail.
    private func makeRow(for key: String, syncs: [ScheduledSync], ownDevicePrefix: String) -> ProbeRow {
        let remote = ICloudDestinationReshape.remoteName(ofKey: key)
        return ProbeRow(
            destinationKey: key,
            syncName: displayName(forKey: key, in: syncs),
            remoteLabel: DeviceIdentifier.displayName(for: remote),
            destinationPath: ICloudDestinationReshape.path(ofKey: key),
            onAnotherDevice: DeviceIdentifier.isDeviceSpecificRemote(remote)
                && !(ownDevicePrefix.isEmpty || remote.hasPrefix(ownDevicePrefix))
        )
    }

    /// What the user called this backup. Falls back to the remote's own name
    /// with the internal device prefix stripped — never to the raw fs string.
    private func displayName(forKey key: String, in syncs: [ScheduledSync]) -> String {
        if let pair = ICloudDestinationReshape.pair(in: syncs, destinationKey: key) {
            return pair.primary.name
        }
        let remote = DeviceIdentifier.displayName(for: ICloudDestinationReshape.remoteName(ofKey: key))
        let path = ICloudDestinationReshape.path(ofKey: key)
        return path.isEmpty ? remote : "\(remote) — \(path)"
    }

    private func setStage(_ stage: ProbeStage, for key: String, entriesRead: Int? = nil) {
        guard let index = probeRows.firstIndex(where: { $0.destinationKey == key }) else { return }
        probeRows[index].stage = stage
        if let entriesRead { probeRows[index].entriesRead = entriesRead }
    }

    /// One destination, observed and planned. Every failure mode becomes a
    /// refusal in the returned plan rather than an exception, so a destination
    /// that cannot be read still appears in the list with its reason.
    ///
    /// TWO LISTINGS, NEVER A WALK. `<dest>` and — only when `<dest>/Apps` is
    /// there and is a directory — `<dest>/Apps`. Those are the only two levels
    /// any operation in the plan names. See the file header for why no refusal
    /// needs more, and what happened to `listingIncomplete`.
    ///
    /// LISTINGS ARE BOUNDED WHEN A HUMAN IS WATCHING, AND NOT OTHERWISE.
    /// `reportingTo` is non-nil exactly for the dry run, and that is also
    /// exactly when a bound is right: nothing has moved, nothing will move
    /// without a further confirmation, and an unreadable destination is a
    /// refusal like any other. The post-execution verification pass
    /// (`reportingTo == nil`) stays UNBOUNDED on purpose — that call decides
    /// whether a destination that has just been rewritten reads back as
    /// reshaped, and answering "we didn't wait long enough" as if it were
    /// "it isn't reshaped" would mark a good reshape as failed.
    ///
    /// - Parameter reportingTo: destination key whose progress row to update,
    ///   or nil for the post-execution verification pass, which is not part of
    ///   any dry run the user is watching.
    private struct ProbeReading {
        var plan: ICloudDestinationReshape.Plan
        var attempt: ICloudDestinationReshape.ProbeAttempt
    }

    private func probePlan(
        for primary: ScheduledSync,
        config: String,
        reportingTo progressKey: String? = nil
    ) async -> ProbeReading {
        let key = ICloudDestinationReshape.destinationKey(for: primary)
        var backendType = ICloudDestinationReshape.resolveBackendType(
            remotes: knownRemotes, config: config, remoteName: primary.destinationRemote
        )
        // The parsed list can be empty in a window that never triggered a load,
        // and the config text is encrypted for anyone using a conf password.
        // rclone knows; ask it.
        if backendType.isEmpty {
            backendType = await backendTypeViaServer(primary.destinationRemote)
        }

        func refusing(
            _ refusal: ICloudDestinationReshape.Refusal,
            attempt: ICloudDestinationReshape.ProbeAttempt = .planned
        ) -> ProbeReading {
            var plan = ICloudDestinationReshape.Plan(
                destinationKey: key,
                remote: primary.destinationRemote,
                destinationPath: ICloudDestinationReshape.normalizedPath(primary.destinationPath),
                backendType: backendType,
                capability: ICloudDestinationReshape.capability(forBackendType: backendType)
            )
            plan.refusals = [refusal]
            return ProbeReading(plan: plan, attempt: attempt)
        }

        guard let remote = primary.destinationRemote, !remote.isEmpty else {
            return refusing(.localDestinationNotSupported)
        }

        let destinationPath = ICloudDestinationReshape.normalizedPath(primary.destinationPath)

        /// A listing either produced entries or produced the reading this whole
        /// destination stops at.
        enum ReadStep {
            case entries([DirectRemoteFile])
            case stop(ProbeReading)
        }

        /// One listing, bounded only while the user is watching a dry run.
        func read(_ path: String) async -> ReadStep {
            guard progressKey != nil else {
                do {
                    return .entries(try await list(remote: remote, path: path))
                } catch {
                    return .stop(refusing(.destinationUnreadable(message: error.localizedDescription)))
                }
            }
            switch await boundedList(remote: remote, path: path, label: key) {
            case .files(let files):
                return .entries(files)
            case .failed(let message):
                return .stop(refusing(.destinationUnreadable(message: message)))
            case .timedOut:
                return .stop(refusing(
                    ICloudDestinationReshape.listingTimedOutRefusal(
                        path: path.isEmpty ? remote : path,
                        seconds: Int(self.listingTimeout)
                    ),
                    attempt: .timedOut
                ))
            case .neverStarted(let occupant, let waited):
                // Remembered so the destinations behind this one are told the
                // truth too — that the queue was busy — instead of being told
                // this destination is "not answering", which it never was.
                queueOccupantAtLastWait = occupant
                return .stop(refusing(
                    ICloudDestinationReshape.listingQueueBusyRefusal(
                        occupant: occupant, seconds: Int(waited)
                    ),
                    attempt: .timedOut
                ))
            case .cancelled:
                return .stop(refusing(
                    .destinationUnreadable(message: "the dry run was cancelled while it was being read."),
                    attempt: .cancelled
                ))
            }
        }

        if let progressKey { setStage(.readingTopLevel, for: progressKey, entriesRead: 0) }
        let rootFiles: [DirectRemoteFile]
        switch await read(destinationPath) {
        case .entries(let files): rootFiles = files
        case .stop(let reading): return reading
        }
        if let progressKey { setStage(.readingTopLevel, for: progressKey, entriesRead: rootFiles.count) }

        let rootEntries = rootFiles.map {
            ICloudDestinationReshape.DirectoryEntry(name: $0.name, isDirectory: $0.isDirectory, size: $0.size)
        }

        // Only list `Apps` when the top level says it is a directory. Listing a
        // name that is a file, or is not there, would surface as an error and
        // be reported as an unreadable DESTINATION — burying the two refusals
        // that describe exactly this shape.
        let appsEntry = rootEntries.first { $0.name == ICloudDestinationReshape.appsFolderName }
        var appsEntries: [ICloudDestinationReshape.DirectoryEntry]?
        var appsFiles: [DirectRemoteFile] = []
        if appsEntry?.isDirectory == true {
            if let progressKey { setStage(.readingAppsFolder, for: progressKey, entriesRead: rootFiles.count) }
            switch await read(ICloudDestinationReshape.joined(
                destinationPath, ICloudDestinationReshape.appsFolderName
            )) {
            case .entries(let files): appsFiles = files
            case .stop(let reading): return reading
            }
            appsEntries = appsFiles.map {
                ICloudDestinationReshape.DirectoryEntry(name: $0.name, isDirectory: $0.isDirectory, size: $0.size)
            }
            if let progressKey {
                setStage(.readingAppsFolder, for: progressKey, entriesRead: rootFiles.count + appsFiles.count)
            }
        }

        // A listing returned at the pagination cap may have names missing from
        // it, and a missing name is a child that never gets demoted and then
        // reads back as a promoted container. Refuse rather than plan from it.
        let complete = rootFiles.count < Self.directoryListingCap
            && appsFiles.count < Self.directoryListingCap

        // ONE MORE LISTING, TO ANSWER A QUESTION THAT WAS BLOCKING A WHOLE
        // DESTINATION.
        //
        // Without it the planner cannot tell "an interrupted repair left a
        // stale record" from "there are two copies", and refused on both —
        // handing the user a paragraph asking them to go and look inside
        // com~apple~CloudDocs by hand. It costs one directory read to answer
        // that here, and only when the folder exists.
        var cloudDocsEntries: [ICloudDestinationReshape.DirectoryEntry]?
        if rootEntries.contains(where: {
            $0.name == ICloudDestinationReshape.cloudDocsFolderName && $0.isDirectory
        }) {
            let path = ICloudDestinationReshape.joined(
                destinationPath, ICloudDestinationReshape.cloudDocsFolderName)
            if let listed = try? await list(remote: remote, path: path) {
                cloudDocsEntries = listed.map {
                    ICloudDestinationReshape.DirectoryEntry(
                        name: $0.name, isDirectory: $0.isDirectory, size: $0.size)
                }
            }
        }

        let layout = ICloudDestinationReshape.makeShallowLayout(
            remote: remote,
            destinationPath: destinationPath,
            backendType: backendType,
            rootEntries: rootEntries,
            appsEntries: appsEntries,
            cloudDocsEntries: cloudDocsEntries,
            listingComplete: complete
        )
        return ProbeReading(
            plan: ICloudDestinationReshape.plan(
                layout: layout,
                journal: ICloudReshapeJournalStore.journal(for: key, defaults: environment.journalDefaults)
            ),
            attempt: .planned
        )
    }

    // MARK: Sizes (opt-in, streamed, never on the critical path)

    /// Walk the subtree behind every unmeasured move of one destination and
    /// fill its byte and file totals in, publishing after EACH one.
    ///
    /// Separate from the probe on purpose: this is the expensive part — a full
    /// recursive listing per moved folder — and it buys description, not
    /// correctness. Nothing about the plan's operations, its ordering or its
    /// refusals changes; only what the plan can SAY about what each move
    /// carries. The one place it is load-bearing is a copy-then-delete backend,
    /// where the byte total is the price, and there `Candidate.mustMeasure…`
    /// makes it a precondition of confirming rather than a nicety.
    func measureSizes(for destinationKey: String) async {
        guard !isBusy else { return }
        isBusy = true
        cancelRequested = false
        defer { isBusy = false; cancelRequested = false; sizing = nil }
        await measureSizesInner(for: destinationKey)
    }

    /// Every destination with unmeasured moves, in order, streaming throughout.
    func measureAllSizes() async {
        guard !isBusy else { return }
        isBusy = true
        cancelRequested = false
        defer { isBusy = false; cancelRequested = false; sizing = nil }

        for key in candidates.filter(\.hasUnmeasuredMoves).map(\.id) {
            guard !cancelRequested else { break }
            await measureSizesInner(for: key)
        }
    }

    private func measureSizesInner(for destinationKey: String) async {
        // A recursive walk has no bound and cannot have an honest one — a
        // folder with hundreds of thousands of files legitimately takes
        // minutes, so "slow" and "stopped" are indistinguishable from out here.
        // What CAN be checked is whether the one queue it would run on is
        // already held by a listing nobody is waiting for any more. Starting
        // into that is a guaranteed hang with a spinner on top.
        if await waitForGoQueueToDrain() {
            note("Sizes were not measured: an earlier listing still hasn’t come back and every rclone request shares one queue behind it. Nothing was changed.")
            return
        }
        guard let index = candidates.firstIndex(where: { $0.id == destinationKey }),
              let remote = candidates[index].plan.remote
        else { return }

        let pending = candidates[index].plan.operations.filter { !$0.sizeKnown }
        guard !pending.isEmpty else { return }
        sizing = SizingProgress(destinationKey: destinationKey, completedMoves: 0,
                                totalMoves: pending.count, currentPath: pending[0].sourcePath)

        var done = 0
        for operation in pending {
            guard !cancelRequested else { break }
            sizing = SizingProgress(destinationKey: destinationKey, completedMoves: done,
                                    totalMoves: pending.count, currentPath: operation.sourcePath)

            var bytes: Int64 = 0
            var files = 0
            var measured = false
            do {
                let listing = try await environment.listBackupContents(
                    remote: remote,
                    snapshotPath: operation.sourcePath,
                    maxEntries: Self.listingEntryCap
                )
                // A capped or partial walk cannot produce a TOTAL, only a
                // floor, so it leaves the move unmeasured rather than
                // understating it.
                if listing.complete {
                    for item in listing.items where !item.isDir {
                        bytes += max(0, item.size)
                        files += 1
                    }
                    measured = true
                } else {
                    note("‘\(operation.sourcePath)’ could not be listed all the way through, so its size is still unknown.")
                }
            } catch {
                note("Could not measure ‘\(operation.sourcePath)’: \(error.localizedDescription)")
            }

            done += 1
            // Re-find the row each time: the user may have re-probed, and
            // writing a size into a plan that no longer exists would be
            // writing it into the wrong plan.
            guard measured,
                  let current = candidates.firstIndex(where: { $0.id == destinationKey }),
                  let opIndex = candidates[current].plan.operations.firstIndex(where: { $0.id == operation.id })
            else { continue }
            candidates[current].plan.operations[opIndex].byteCount = bytes
            candidates[current].plan.operations[opIndex].fileCount = files
            candidates[current].plan.operations[opIndex].sizeKnown = true
            // Measuring changes the plan's fingerprint, so any tick the user
            // had already put on this destination is now stale — which is the
            // point. See `Plan.fingerprint`.
            sizing = SizingProgress(destinationKey: destinationKey, completedMoves: done,
                                    totalMoves: pending.count, currentPath: operation.sourcePath)
        }

        if let current = candidates.firstIndex(where: { $0.id == destinationKey }),
           candidates[current].plan.sizesAreMeasured {
            note("Measured \(destinationKey): \(candidates[current].plan.totalFiles) files, "
                 + "\(ICloudDestinationReshape.formatBytes(candidates[current].plan.totalBytes)).")
        }
    }

    // MARK: What the window offers

    /// Every destination that can be repaired.
    var repairableCandidates: [Candidate] { candidates.filter(\.willRun) }
    /// Every destination that cannot, so the window can list them rather than
    /// let them vanish.
    var skippedCandidates: [Candidate] { candidates.filter { !$0.willRun } }

    // MARK: Execute

    /// The executor's gate: did the user approve EXACTLY this plan? Anything
    /// that changes the plan changes its fingerprint, so an approval cannot
    /// survive the plan it was given for.
    ///
    /// There is no longer a per-destination `confirm`/`revoke` pair, because
    /// there is no longer a per-destination checkbox — see `repairAll`. The
    /// fingerprint itself is untouched and is still checked before the first
    /// operation of every destination.
    func isConfirmed(_ candidate: Candidate) -> Bool {
        confirmedFingerprints[candidate.plan.destinationKey] == candidate.plan.fingerprint
    }

    /// THE ONE BUTTON. Repairs every destination that can be repaired, in one
    /// decision, with one bar.
    ///
    /// The fingerprint machinery is untouched and still the executor's gate —
    /// what changed is WHEN it is stamped. It used to be a checkbox per
    /// destination that the user re-ticked every time a measurement altered the
    /// plan; it is now stamped from the plans on screen at the instant the
    /// button is pressed, which is the same guarantee (the executor runs
    /// exactly the plan that was rendered, or nothing) expressed as one
    /// decision instead of N. A plan that changes after the press — a sync that
    /// started, a pair that vanished — is still caught by `execute`'s own
    /// last-moment preflight, which is where that check belongs.
    func repairAll() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        let queue = repairableCandidates
        guard !queue.isEmpty else { return }
        for candidate in queue {
            confirmedFingerprints[candidate.plan.destinationKey] = candidate.plan.fingerprint
        }
        await runQueue(queue)
    }

    /// ONE press after a failure: re-read the destinations, then carry on.
    ///
    /// WHY THIS IS NOT "PRESS REPAIR AGAIN"
    /// ------------------------------------
    /// The plans on screen after a failure describe the destination as it was
    /// BEFORE the attempt, and part of it has since moved. Running them would
    /// re-issue steps that already succeeded. That is why the window has never
    /// offered a bare Repair button here, and that protection is untouched.
    ///
    /// What this removes is the two-press dance, not the protection. It re-probes
    /// FIRST — which clears every confirmed fingerprint, rebuilds every plan from
    /// what is at the destination right now, and re-derives resume state from
    /// observation — and only then hands the freshly observed plans to
    /// `repairAll`, which stamps the fingerprint gate from THOSE plans. A stale
    /// plan cannot reach the executor by this path any more than by the other
    /// one: there is no plan in existence at the moment `repairAll` is called
    /// that was not built by the probe two lines above it, and `execute` still
    /// runs its own last-moment preflight on top.
    ///
    /// AND A REFUSAL STOPS IT
    /// ----------------------
    /// If the fresh read refuses the destination that failed — a collision that
    /// has appeared, a sync that started, a tree the journal now contradicts —
    /// this does NOT continue. The refusal is the thing the user needs to read,
    /// and continuing past it is exactly what "re-check before resuming" is for.
    func retryAfterFailure() async {
        guard !isBusy else { return }
        guard case .failed(let failure) = phase else { return }
        let key = failure.destinationKey

        await probe()

        // Whatever the read found, the decision about it is pure and tested —
        // see `resumeAfterFailure`. Note the inputs: the plan handed in is the
        // one the probe on the line above produced, and `repairAll` below stamps
        // its fingerprints from those same fresh plans. No plan from before the
        // failure exists anywhere in this function.
        let fresh = candidates.first(where: { $0.plan.destinationKey == key })
        let decision = ICloudDestinationReshape.resumeAfterFailure(
            destinationName: fresh?.primaryName ?? failure.destinationName,
            readCompleted: phase == .ready && !lastProbeWasCancelled,
            freshPlan: fresh?.plan,
            preflightRefusals: fresh?.preflightRefusals ?? []
        )

        switch decision {
        case .stop(let reason):
            note("Repair not continued: \(reason)")
        case .proceed:
            await repairAll()
        }
    }

    /// Run a queue of approved destinations, one at a time, publishing
    /// determinate progress across all of them.
    ///
    /// Stops at the FIRST failure, in either sense of stop: the destination is
    /// left where the last verified operation put it, its journal records
    /// exactly that, and no later destination is started.
    private func runQueue(_ queue: [Candidate]) async {
        let schedule = ICloudDestinationReshape.RepairSchedule(
            plans: queue.map { (key: $0.plan.destinationKey,
                                name: $0.primaryName,
                                operationCount: $0.plan.operations.count) }
        )
        repairSchedule = schedule
        repairProgress = schedule.progress(
            destinationIndex: 0, stepIndex: 0,
            description: queue.first?.plan.operations.first?.stepDescription ?? "Starting"
        )
        // `.running` from the FIRST instant, not from the first move. The
        // last-moment preflight and the pause happen before any operation, and
        // leaving the phase at `.ready` across them showed a live Repair button
        // over a repair that had already begun.
        if let first = queue.first, let firstOperation = first.plan.operations.first {
            phase = .running(destinationKey: first.plan.destinationKey, operationID: firstOperation.id)
        }

        for (index, candidate) in queue.enumerated() {
            let ok = await execute(candidate, schedule: schedule, destinationIndex: index)
            guard ok else { return }
        }

        repairProgress = schedule.completed()
        phase = .finished
    }

    private func execute(
        _ candidate: Candidate,
        schedule: ICloudDestinationReshape.RepairSchedule,
        destinationIndex: Int
    ) async -> Bool {
        let key = candidate.plan.destinationKey
        let name = candidate.primaryName
        let stepCount = candidate.plan.operations.count + 1

        /// Failures before the first move: nothing has been touched at all.
        func failBeforeStarting(_ reason: String) {
            let failure = ICloudDestinationReshape.repairFailure(
                destinationKey: key, destinationName: name,
                stepDescription: "Last-moment safety check",
                stepNumber: 1, stepCount: stepCount, completedSteps: 0,
                sourcePath: candidate.plan.destinationPath, targetPath: nil,
                reason: reason, pausedSyncNames: []
            )
            phase = .failed(failure)
            note("✗ \(failure.headline): \(reason)")
        }

        guard isConfirmed(candidate) else {
            failBeforeStarting("the plan changed between being read and being started, so it was not run.")
            return false
        }
        guard let remote = candidate.plan.remote else {
            failBeforeStarting("this destination has no remote to address.")
            return false
        }

        // Re-check the two configuration facts at the last possible moment. A
        // sync that started between the dry run and the button press would race
        // the reshape, and that is the one race that cannot be recovered from.
        let syncs = environment.scheduledSyncs
        let runningIDs = environment.runningSyncIDs
        let refusals = ICloudDestinationReshape.preflight(
            syncs: syncs,
            destinationKey: key,
            runningSyncIDs: runningIDs,
            mobileDocumentsBookmark: environment.homeFolderBookmark
        )
        guard refusals.isEmpty, let pair = ICloudDestinationReshape.pair(in: syncs, destinationKey: key) else {
            failBeforeStarting(refusals.first?.explanation ?? "the sync pair is no longer there.")
            return false
        }

        let pausedNames = [pair.primary.name, pair.companion.name]

        /// Failures once work has begun. Everything the card needs, built from
        /// the operation that failed rather than from a flattened sentence.
        func fail(
            at stepIndex: Int,
            description: String,
            sourcePath: String,
            targetPath: String?,
            reason: String,
            attempts: Int = 1
        ) {
            let failure = ICloudDestinationReshape.repairFailure(
                destinationKey: key, destinationName: name,
                stepDescription: description,
                stepNumber: stepIndex + 1, stepCount: stepCount,
                completedSteps: stepIndex,
                sourcePath: sourcePath, targetPath: targetPath,
                reason: reason, pausedSyncNames: pausedNames,
                attempts: attempts,
                // What the interior merge got through before it stopped. Zero
                // for a step that is a single rename, which is why the sentence
                // it drives only appears when there is something to say.
                partialItemsMoved: interiorMoved
            )
            phase = .failed(failure)
            note("✗ \(failure.headline): \(reason)")
        }

        // PAUSE. Both halves, before the first byte moves.
        pause(pair.primary)
        pause(pair.companion)
        note("Paused ‘\(pair.primary.name)’ and ‘\(pair.companion.name)’.")

        var journal = ICloudReshapeJournalStore.journal(for: key, defaults: environment.journalDefaults)
            ?? ICloudDestinationReshape.Journal(destinationKey: key)
        journal.lastError = nil
        ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)

        for (stepIndex, operation) in candidate.plan.operations.enumerated() {
            phase = .running(destinationKey: key, operationID: operation.id)
            repairProgress = schedule.progress(
                destinationIndex: destinationIndex,
                stepIndex: stepIndex,
                description: operation.stepDescription
            )
            // BEFORE the first promotion, never after. From this point on a
            // name at `<dest>` is a promoted container, not a CloudDocs child
            // awaiting demotion, and a resume has to know that even if the
            // journal write for an individual promotion is lost to a crash.
            // See `Journal.demotePhaseCompletedAt`.
            if operation.kind == .promote, !journal.demotePhaseIsComplete {
                journal.demotePhaseCompletedAt = Date()
                journal.updatedAt = journal.demotePhaseCompletedAt ?? Date()
                ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)
            }
            // ONE step, with its bounded retry. Every attempt re-observes before
            // it repeats anything, so the verify-before-proceed invariant holds
            // per ATTEMPT and not merely per step — see `runStep`.
            switch await runStep(operation, remote: remote,
                                 capability: candidate.plan.capability,
                                 backendType: candidate.plan.backendType, schedule: schedule,
                                 destinationIndex: destinationIndex, stepIndex: stepIndex) {
            case .succeeded(let attempts):
                journal.markCompleted(operation)
                ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)
                let suffix = attempts > 1 ? " (on attempt \(attempts))" : ""
                note("✓ \(operation.describe(capability: candidate.plan.capability))\(suffix)")
            case .failed(let reason, let attempts):
                journal.lastError = reason
                journal.updatedAt = Date()
                ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)
                fail(at: stepIndex,
                     description: operation.stepDescription,
                     sourcePath: operation.sourcePath,
                     // A create carries `targetPath == sourcePath` so the plan
                     // can treat every operation uniformly. The failure card
                     // must not: "moves ‘X’ to ‘X’. One of the two holds the
                     // folder" is nonsense written about a mkdir. Nil selects
                     // the sentence that just names the path it acted on.
                     targetPath: operation.kind == .createCloudDocsFolder ? nil : operation.targetPath,
                     reason: reason,
                     attempts: attempts)
                return false
            }
        }

        // The tail step, and the reason `stepCount` is operations + 1: confirm
        // the finished shape by OBSERVING it, not by counting our own
        // successes, then merge the pair. `markCompleted` is what unlocks the
        // collapse, so it must be gated on the tree actually looking unified.
        let tailIndex = candidate.plan.operations.count
        repairProgress = schedule.progress(
            destinationIndex: destinationIndex,
            stepIndex: tailIndex,
            description: "Checking and merging"
        )
        let verified = await probePlan(
            for: pair.primary, config: environment.loadConfig()
        ).plan
        guard verified.alreadyReshaped else {
            let message = "every step ran, but reading the destination back does not show the merged layout."
            journal.lastError = message
            ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)
            fail(at: tailIndex, description: "Checking the new layout",
                 sourcePath: candidate.plan.destinationPath, targetPath: nil,
                 reason: message)
            return false
        }

        journal.finishedAt = Date()
        journal.updatedAt = journal.finishedAt ?? Date()
        ICloudReshapeJournalStore.save(journal, defaults: environment.journalDefaults)
        ICloudReshapeJournalStore.markCompleted(key, defaults: environment.journalDefaults)
        note("Destination \(key) is now in the unified layout.")

        // MERGE. Immediately, in the same turn — the window between a reshaped
        // destination and a collapsed pair is the one window in which the
        // app-data healer could re-seed a companion pointing at the ‘Apps’
        // folder we just removed.
        let merged = environment.applyICloudUnificationAfterReshape()
        guard merged else {
            fail(at: tailIndex, description: "Merging the two backups",
                 sourcePath: candidate.plan.destinationPath, targetPath: nil,
                 reason: "the destination is now in the merged layout, but the two backup jobs were not combined into one.")
            return false
        }
        note("Merged ‘\(pair.companion.name)’ into ‘\(pair.primary.name)’.")

        // Re-enable the SURVIVOR only. The companion no longer exists; if it
        // somehow does, it stays off.
        if let survivor = environment.scheduledSyncs.first(where: { $0.id == pair.primary.id }) {
            var updated = survivor
            updated.isEnabled = true
            environment.updateScheduledSync(updated)
            note("Re-enabled ‘\(updated.name)’.")
        }
        return true
    }

    // MARK: One step, with its retry

    /// How many times one step may be tried, and how long between tries.
    /// See `ICloudDestinationReshape.StepRetryPolicy` for why it is this small.
    static let stepRetryPolicy = ICloudDestinationReshape.StepRetryPolicy.standard

    private enum StepOutcome {
        case succeeded(attempts: Int)
        case failed(reason: String, attempts: Int)
    }

    /// Perform ONE operation, prove it, and try again a bounded number of times
    /// if — and only if — the failure was plausibly transient.
    ///
    /// THE THREE RULES THIS FUNCTION EXISTS TO HOLD
    /// -------------------------------------------
    ///  1. Only transient failures are retried. `ReshapeError` — the
    ///     verification mismatches, "source still present", a malformed step, a
    ///     non-empty `Apps` folder — is structural BY TYPE and never retried,
    ///     whatever its text says. Everything else is classified by message
    ///     through `failureKind(forMessage:)`, whose default is structural.
    ///  2. A retry re-observes from scratch. Attempt 2 does not resume attempt
    ///     1; it looks at the destination first and only repeats the operation
    ///     if the fresh look says nothing landed. That is what stops a move
    ///     being issued twice when the first one actually succeeded and only its
    ///     reply was lost.
    ///  3. Progress keeps moving on screen. Every attempt and every second of
    ///     backoff is published, so a step being retried says so rather than
    ///     looking like a step that is stuck.
    private func runStep(
        _ operation: ICloudDestinationReshape.Operation,
        remote: String,
        /// How this destination's backend relocates a folder. Decides whether a
        /// whole-folder move is one metadata call or a tree walk in disguise.
        capability: ICloudDestinationReshape.MoveCapability,
        backendType: String,
        schedule: ICloudDestinationReshape.RepairSchedule,
        destinationIndex: Int,
        stepIndex: Int
    ) async -> StepOutcome {
        currentBackendType = backendType
        let policy = timing.stepRetryPolicy

        /// Republish the same step with its attempt number — and, while backing
        /// off, the seconds left. `completedSteps` is untouched by all of this,
        /// which is what keeps the bar monotone across retries.
        func publish(attempt: Int, waiting: TimeInterval? = nil) {
            repairProgress = schedule.progress(
                destinationIndex: destinationIndex,
                stepIndex: stepIndex,
                description: operation.stepDescription,
                attempt: attempt,
                maxAttempts: policy.maxAttempts,
                retryDelayRemaining: waiting
            )
        }

        /// Wait, then say whether the wait completed. Sliced so a cancelled task
        /// stops within a quarter of a second rather than at the end of the
        /// backoff, and so the window counts down instead of freezing.
        func waitBeforeAttempt(_ next: Int, seconds: TimeInterval) async -> Bool {
            var remaining = seconds
            while remaining > 0 {
                if Task.isCancelled || cancelRequested { return false }
                // Published as the attempt that is COMING, not the one that just
                // failed: the wait is exactly when the user needs to read
                // "Retrying step 4 of 22 — attempt 2 of 3", and a card that only
                // said so once the wait was over would be silent for the whole
                // period it is meant to explain.
                publish(attempt: next, waiting: remaining)
                let slice = min(0.25, remaining)
                do {
                    try await Task.sleep(nanoseconds: Self.nanoseconds(slice))
                } catch {
                    return false
                }
                remaining -= slice
            }
            return !Task.isCancelled && !cancelRequested
        }

        let step = ICloudDestinationReshape.RetryingStep(
            policy: policy,
            kind: operation.kind,
            performAndVerify: { [self] in
                try await perform(operation, remote: remote, capability: capability)
                try await verify(operation, remote: remote)
            },
            observe: { [self] in try await self.observe(operation, remote: remote) },
            classify: { error in
                // RULE 1, stated in code: a `ReshapeError` is a structural fact
                // about the destination — a verification mismatch, a source
                // still present after a move, a non-empty `Apps` folder — so it
                // short-circuits the message classifier entirely. Everything
                // else is judged by its text, and that judgement defaults to
                // structural.
                error is ReshapeError
                    ? .structural
                    : ICloudDestinationReshape.failureKind(forMessage: error.localizedDescription)
            },
            wait: { seconds, next in
                await waitBeforeAttempt(next, seconds: seconds)
            },
            announce: { [self] attempt, maxAttempts, previousFailure in
                publish(attempt: attempt)
                guard let previousFailure else { return }
                note("↻ \(operation.stepDescription) failed: \(previousFailure) Trying again — attempt \(attempt) of \(maxAttempts). The destination is re-checked first, so a step that actually finished is not repeated.")
            }
        )

        switch await step.run() {
        case .succeeded(let attempts, let reconciled):
            if reconciled {
                note("↻ \(operation.stepDescription): the previous attempt had in fact completed — confirmed at the destination, not repeated.")
            }
            return .succeeded(attempts: attempts)
        case .failed(let reason, let attempts):
            return .failed(reason: reason, attempts: attempts)
        case .ambiguous(let attempts):
            let target = operation.targetPath.map { "‘\($0)’ exists too" } ?? "it cannot be repeated safely"
            return .failed(
                reason: "‘\(operation.sourcePath)’ is still there after the step failed, and \(target). Two copies may exist, so the step was NOT tried again — nothing will be moved on top of them.",
                attempts: attempts
            )
        case .cancelled(let reason, let attempts):
            return .failed(reason: "\(reason) The repair was stopped while waiting to try again.",
                           attempts: attempts)
        }
    }

    /// Observe one step's effect from scratch, expressed as an observation
    /// rather than as a thrown error.
    ///
    /// This is `verify` used as a LOOK rather than as a gate: the same two
    /// listings and the same standard of proof, but its answer feeds
    /// `ICloudDestinationReshape.reconciliation` instead of ending the repair. A
    /// listing that itself fails RETHROWS — "I could not look" must never be
    /// read as "there is nothing there".
    private func observe(
        _ operation: ICloudDestinationReshape.Operation,
        remote: String
    ) async throws -> ICloudDestinationReshape.VerificationOutcome {
        do {
            try await verify(operation, remote: remote)
            return .satisfied
        } catch let error as ReshapeError {
            switch error {
            case .notFoundAfterOperation:
                return .targetMissing
            case .sourceStillPresent:
                return .sourceStillPresent
            case .emptySourceRemains:
                return .emptySourceRemains
            case .malformedOperation, .appsFolderNotEmpty:
                return .malformed
            case .folderNotEmptyAfterMerge:
                return .malformed
            case .cancelledMidMerge:
                // Cancel is not an observation. `verify` never raises it —
                // only `moveFolder` does, and that is a failed ACT, not a
                // failed look — so rethrow rather than inventing a finding.
                throw error
            }
        }
        // Anything else is a failed LOOK, not a finding. Rethrown so the retry
        // driver treats it as "could not observe" rather than as "nothing here".
    }

    // MARK: One operation

    private func perform(_ operation: ICloudDestinationReshape.Operation,
                         remote: String,
                         capability: ICloudDestinationReshape.MoveCapability) async throws {
        // EVERY step, not just the ones with an interior. This used to live in
        // the move branch alone, so a create or a delete inherited the last
        // folder merge's counters and the failure card announced that
        // "Creating the iCloud Drive folder" had already moved 1 item.
        beginInteriorProgress()
        switch operation.kind {
        case .createCloudDocsFolder:
            try await environment.createDirectory(remote: remote, path: operation.sourcePath)
        case .setAsideDuplicate, .setAsideSystemFile, .demote, .promote:
            guard let target = operation.targetPath else {
                throw ReshapeError.malformedOperation(operation.id)
            }
            // A FILE IS NOT A FOLDER, AND THE PLAN ALREADY KNOWS WHICH.
            //
            // Top-level entries are not all directories: `Desktop.rclonelink`
            // is rclone's placeholder for a symlink, and there can be loose
            // files beside the folders. Running one through `moveFolder`
            // created a DIRECTORY at the destination named after the file,
            // moved nothing into it, and then ran an rmdir at the file's own
            // path — which is a delete aimed at data, saved only by the
            // backend refusing it. It surfaced as "‘…/Desktop.rclonelink’ was
            // not there afterwards": correct, because nothing had been moved
            // there.
            //
            // `isDirectory` comes off the destination's own listing row, so
            // this is not a guess.
            guard operation.isDirectory else {
                try await environment.moveServerSide(
                    remote: remote, sourcePath: operation.sourcePath, targetPath: target)
                interiorMoved += 1
                publishInteriorProgress()
                return
            }
            try await moveFolder(remote: remote, source: operation.sourcePath,
                                 target: target, capability: capability)
        case .removeAppsFolder:
            // The ONE delete in this file, and it only ever removes an empty
            // directory: if anything is still inside, the promotion that should
            // have emptied it did not finish, and deleting would destroy it.
            // Already gone is the outcome this step wants. Resume re-runs
            // steps whose work may be done, and a previous attempt that got as
            // far as deleting ‘Apps’ must not make the next one fail on its
            // absence.
            let parentEntries = (try? await list(remote: remote, path: parentPath(of: operation.sourcePath))) ?? []
            let appsName = lastComponent(of: operation.sourcePath)
            guard parentEntries.contains(where: { $0.name == appsName }) else { return }

            let remaining = try await listAllowingMissing(remote: remote, path: operation.sourcePath)
            guard remaining.isEmpty else {
                throw ReshapeError.appsFolderNotEmpty(remaining.map(\.name).sorted())
            }
            do {
                try await environment.delete(
                    remote: remote, path: operation.sourcePath, isDirectory: true
                )
            } catch {
                guard Self.describesAMissingObject(error) else { throw error }
            }
        }
    }


    /// Relocate one folder, preferring the provider's own rename and falling
    /// back to a CHILD-AT-A-TIME move that reports progress.
    ///
    /// WHY THIS IS NOT JUST `moveServerSide`
    /// -------------------------------------
    /// On a backend that implements `DirMove` — pcloud, drive, sftp and the
    /// rest of `serverSideRenameBackends` — relocating a folder is one API call
    /// and no bytes move. That is what the plan promises and what normally
    /// happens.
    ///
    /// But `DirMove` refuses when the destination directory ALREADY EXISTS, and
    /// the Go binding answers that refusal by silently walking the tree and
    /// moving every file individually (`rclone.go`, "falling back to
    /// copy+delete"). All of that happens inside ONE call that returns only
    /// when the whole subtree is done. Observed 2026-08-05: a resumed repair
    /// spent EIGHT HOURS on "Step 1 of 74", moving 16,000+ files one at a time,
    /// with a progress bar that could not move because nothing had returned.
    ///
    /// The destination existing is precisely the RESUME case — the state a
    /// second press of Repair is guaranteed to be in — so the slow path was not
    /// an edge case, it was the common one.
    ///
    /// So: if the destination does not exist, take the one-call rename. If it
    /// does, move the children one at a time. Each child's own destination
    /// then does not exist, so each child gets the fast path — a resumed merge
    /// becomes N quick renames instead of one opaque tree walk — and every one
    /// of them is a visible tick of progress.
    private func moveFolder(remote: String, source: String, target: String,
                            capability: ICloudDestinationReshape.MoveCapability) async throws {
        // Does the destination already exist? One cheap listing of its parent.
        let targetName = lastComponent(of: target)
        let targetParent = parentPath(of: target)
        let siblings = (try? await list(remote: remote, path: targetParent)) ?? []
        var targetExists = siblings.contains { $0.name == targetName && $0.isDirectory }

        // IS THE SOURCE STILL THERE?
        //
        // Resume means re-running steps whose work may already be done. A
        // folder an earlier attempt finished moving is simply GONE from the
        // source side — and asking rclone to move something that is not there
        // fails deep inside the Go fallback with "failed to list directory:
        // directory not found", which reads as a broken repair rather than as
        // a step that has nothing left to do.
        //
        // Absent source + present target is the signature of a completed move.
        // Absent source + absent target is checked by `verify` immediately
        // after this returns, so a genuinely missing folder is still caught —
        // this only declines to treat "already done" as a failure.
        let sourceName = lastComponent(of: source)
        let sourceParent = parentPath(of: source)
        let sourceSiblings = (try? await list(remote: remote, path: sourceParent)) ?? []
        if !sourceSiblings.contains(where: { $0.name == sourceName }) {
            if targetExists {
                interiorMoved += 1
                publishInteriorProgress()
            }
            return
        }

        // FAST PATH, NOW THAT IT EXISTS.
        //
        // A folder whose destination is free is relocated by the provider in
        // ONE call — pcloud, drive, sftp and the rest of
        // `serverSideRenameBackends` all implement `DirMove`. It counts as the
        // single item the user sees move, because that is what happens.
        //
        // This was dead code until the framework was rebuilt: the Go binding's
        // same-remote test compared two parent DIRECTORIES rather than the two
        // remotes (`fspath.Split` returns parent+leaf), so `DirMove` was never
        // attempted and the call quietly degraded to a per-file walk inside
        // itself — 49 directory moves, 49 fallbacks, zero attempts, eight hours
        // on one step. With that fixed the fast path is real, and taking it is
        // worth far more than watching a counter tick.
        // …AND ONLY WHERE A FOLDER RENAME EXISTS.
        //
        // On a backend with `DirMove` this is one metadata call. On one
        // without — S3, B2, the object stores — rclone answers the same
        // request by walking the tree itself and copying every object, which
        // is the invisible path all over again, and worse: its walk has no
        // tolerance for an object a previous attempt already moved, so a
        // resumed repair dies on
        //
        //     failed to move subdirectory …: failed to move file …:
        //     S3: CopyObject … NoSuchKey: The specified key does not exist.
        //
        // Which is exactly what happened on Stronghold. So the whole-folder
        // call is reserved for backends that really do rename; everywhere else
        // we walk it here, where an already-moved item is understood, the
        // moves run in parallel, and the count is real.
        if !targetExists, capability == .serverSideRename {
            try await environment.moveServerSide(
                remote: remote, sourcePath: source, targetPath: target)

            // "SUCCESS" IS NOT PROOF THE SOURCE IS GONE. GO AND LOOK.
            //
            // The Go binding tries `DirMove` and, when the backend refuses,
            // walks the tree itself. The tail of that walk purges the source
            // directory and then IGNORES the purge's error:
            //
            //     ⚠️ Files were moved but source directory wasn't deleted
            //     ✅ Directory moved successfully
            //     return nil
            //
            // So a call that reports success can leave an empty husk behind,
            // and nothing here noticed until `verify` — several frames later,
            // with the step already counted and nothing left to do about it:
            //
            //     ‘Backup/iCloud Drive/Documents’ is still there after being
            //     moved to ‘…/com~apple~CloudDocs/Documents’ — two copies may
            //     exist and nothing will be deleted to resolve that
            //
            // That message stopped Fortified at step 1 of 25, repeatedly, on a
            // destination where every byte had in fact already arrived. It is
            // also needlessly frightening: there was one copy, plus an empty
            // directory.
            //
            // Everywhere else in this file the rule is to LOOK rather than to
            // infer, precisely because a return value describes what a call
            // believes it did. This was the one place still taking one at its
            // word, so it is the one place that kept failing. Look — and if
            // the husk is there, do not stop: fall through to the merge path
            // below, which moves anything genuinely left and removes the
            // emptied directory itself.
            if await sourceHasGone(remote: remote, path: source) {
                interiorMoved += 1
                publishInteriorProgress()
                return
            }
            note("‘\(source)’ is still listed after the folder move reported success — finishing it here rather than stopping. Nothing is lost either way: the contents are at ‘\(target)’.")
            targetExists = true
        }
        if !targetExists {
            // Nothing to merge into yet — make the destination and fill it.
            try await environment.createDirectory(remote: remote, path: target)
        }

        // LET RCLONE DO IT.
        //
        // Per-item work either way, but `rclone move` is the tool for per-item
        // work: one Fs, reused connections, its own pipelining, and it treats
        // an already-moved file as nothing to do rather than as an error. The
        // hand-rolled walk below stays only as the fallback for when the RC
        // server cannot be reached at all.
        setEngine("rclone move")
        if await moveFolderViaSync(remote: remote, source: source, target: target) {
            return
        }
        if cancelRequested {
            throw ReshapeError.cancelledMidMerge(
                moved: interiorMoved, of: max(interiorDiscovered, interiorMoved))
        }
        setEngine("item by item")
        note("Falling back to moving ‘\(source)’ item by item — the rclone server could not take the job.")

        // WALK IT HERE, as the fallback. Either the destination already exists
        // (the resume case, where no rename could merge into it anyway) or the
        // backend has no folder rename at all.
        // Everything below ADDS to the step's running totals. Nothing here
        // resets them: this may be the third level of a recursion, and the bar
        // on screen belongs to the whole step, not to this directory.
        let children = try await listAllowingMissing(remote: remote, path: source)
        // This folder is not itself an item that will be moved — it is being
        // replaced by its contents — so it stops counting toward the total the
        // moment we know we have to expand it.
        interiorDiscovered += children.count - 1
        // Files carry their size in the listing, so the byte total sharpens
        // with every directory opened. Sub-folders contribute nothing until
        // they are themselves listed.
        interiorBytesKnown += children.filter { !$0.isDirectory }.reduce(0) { $0 + max(0, $1.size) }
        publishInteriorProgress()

        // FILES IN PARALLEL, DIRECTORIES IN ORDER.
        //
        // One file at a time meant one provider round trip at a time —
        // measured at roughly 1 KB/s, which is latency, not bandwidth. These
        // moves are independent: each touches only its own two paths, with no
        // shared cursor and nothing to interleave. rclone moves files
        // concurrently by default for exactly this reason. The lane is bounded
        // inside `DirectRcloneInterface` so a provider is not hammered.
        //
        // Directories still recurse in order: each lists, decides and deletes,
        // and overlapping that makes a failure much harder to attribute for
        // little gain — the files inside them are already parallel.
        let files = children.filter { !$0.isDirectory }
        let folders = children.filter(\.isDirectory)

        if !files.isEmpty {
            // Captured here because the child tasks below are not on the main
            // actor and must not read the runner's state.
            let env = environment
            let perFileBackoff = timing.perFileBackoff
            try await withThrowingTaskGroup(of: Int64.self) { group in
                var iterator = files.makeIterator()
                var inFlight = 0

                func submit(_ child: DirectRemoteFile) {
                    let from = source.isEmpty ? child.name : "\(source)/\(child.name)"
                    let to = "\(target)/\(child.name)"
                    let size = max(0, child.size)
                    group.addTask {
                        // ONE FILE'S BAD LUCK IS NOT THE DESTINATION'S PROBLEM.
                        //
                        // A folder step can contain tens of thousands of files,
                        // and a single spurious failure among them used to abort
                        // the whole step — and with it the destination and every
                        // step after it. Observed: one
                        //   "Failed to create source filesystem: is a file not a
                        //    directory"
                        // on a Jellyfin poster, and the repair stopped with 24
                        // steps to go. Pressing Retry moved straight past it,
                        // which is the definition of a failure that should have
                        // been absorbed rather than escalated.
                        //
                        // So a file gets its own attempts before it is allowed
                        // to fail the batch. Short waits, because this is per
                        // file and there may be thousands of them.
                        var lastError: Error?
                        for attempt in 0..<Self.perFileAttempts {
                            do {
                                // GO FIRST — THE EVIDENCE CHANGED MY MIND.
                                //
                                // Making the typed RC call primary was a
                                // hypothesis, and rclone's own server log
                                // refuted it: 10,360 `operations/movefile`
                                // requests, every single one answered `object
                                // not found`, while the Go bridge moved those
                                // very paths successfully. The request shape is
                                // identical to the app's working file-browser
                                // move, and trimming slashes changed nothing —
                                // so the RC server and the in-process bridge
                                // are not seeing the same remote, which is a
                                // real bug and a separate one.
                                //
                                // Until that is understood, RC-first costs a
                                // failing HTTPS round trip before EVERY file
                                // and moves nothing. Go moves the data, so Go
                                // goes first.
                                //
                                // The typed call stays as the second attempt,
                                // where it earns its place: the bridge has to
                                // GUESS file-versus-folder from a path, and
                                // when it guesses wrong no amount of repeating
                                // helps — a different method is the only thing
                                // that can.
                                if attempt == 0 {
                                    try await env.moveServerSide(
                                        remote: remote, sourcePath: from, targetPath: to)
                                } else {
                                    do {
                                        try await self.moveFileViaServer(
                                            remote: remote, source: from, target: to)
                                    } catch {
                                        try await env.moveServerSide(
                                            remote: remote, sourcePath: from, targetPath: to)
                                    }
                                }
                                return size
                            } catch {
                                // ASK THE DESTINATION, NOT THE ERROR STRING.
                                //
                                // This used to require the message to match a
                                // known phrasing BEFORE checking, and the list
                                // never kept up: pcloud says "Directory does
                                // not exist", the bridge says "object not
                                // found", and S3 says
                                //
                                //   Not deleting source as copy failed:
                                //   CopyObject 404 NoSuchKey:
                                //   The specified key does not exist.
                                //
                                // 27,864 of those in one run — every one a file
                                // an earlier attempt had already moved, every
                                // one counted as a real failure because the
                                // phrase was not on the list.
                                //
                                // So the phrasing no longer gates anything. ANY
                                // failure asks the same question of the
                                // destination — is the source still there? — and
                                // a source that has gone is a move that already
                                // happened. `sourceHasGone` answers false when
                                // it cannot look, so a failed LOOK still fails.
                                if await self.sourceHasGone(remote: remote, path: from) {
                                    return size
                                }
                                lastError = error
                                if attempt < Self.perFileAttempts - 1 {
                                    try? await Task.sleep(nanoseconds: Self.nanoseconds(perFileBackoff * Double(1 << attempt)))
                                }
                            }
                        }
                        throw lastError ?? ReshapeError.malformedOperation(from)
                    }
                }

                // A fixed number in flight, not thousands queued: Cancel has to
                // stop this promptly, and 40,000 pending tasks cannot.
                while inFlight < Self.parallelMoves, let next = iterator.next() {
                    submit(next); inFlight += 1
                }
                while inFlight > 0 {
                    let movedBytes = try await group.next() ?? 0
                    inFlight -= 1
                    interiorMoved += 1
                    interiorBytesMoved += movedBytes
                    publishInteriorProgress()
                    if cancelRequested {
                        group.cancelAll()
                        // Drain what is already running: those calls cannot be
                        // recalled, and walking away would lose the count of
                        // what actually moved.
                        while inFlight > 0 {
                            _ = try? await group.next()
                            inFlight -= 1
                        }
                        throw ReshapeError.cancelledMidMerge(
                            moved: interiorMoved, of: max(interiorDiscovered, interiorMoved))
                    }
                    if let next = iterator.next() { submit(next); inFlight += 1 }
                }
            }
        }

        for child in folders {
            if cancelRequested {
                throw ReshapeError.cancelledMidMerge(
                    moved: interiorMoved, of: max(interiorDiscovered, interiorMoved))
            }
            let childSource = source.isEmpty ? child.name : "\(source)/\(child.name)"
            let childTarget = "\(target)/\(child.name)"
            try await moveFolder(remote: remote, source: childSource,
                                 target: childTarget, capability: capability)
        }

        // SWEEP, THEN VERIFY.
        //
        // A single listing taken before the moves is not a promise about what
        // is there after them. rclone caches directory listings per Fs, and a
        // provider can report a directory's contents a beat behind its own
        // writes — so a file can be missing from the list we walked and present
        // in the one we check with. That is what surfaced as "the ‘Apps’ folder
        // still contains mail_helper.php" on a folder that is not Apps and had
        // just had that very file moved out of it.
        //
        // Re-listing and moving what is actually there is both the fix and the
        // right behaviour anyway: anything that appears late is a file that
        // still needs to move, whatever the reason it was missed. Bounded,
        // because a source that keeps refilling is a real problem and must not
        // become an infinite loop; progress is required each pass.
        var remaining = try await listAllowingMissing(remote: remote, path: source)
        var sweeps = 0
        while !remaining.isEmpty, sweeps < 3 {
            sweeps += 1
            let before = remaining.count
            for straggler in remaining {
                if cancelRequested {
                    throw ReshapeError.cancelledMidMerge(
                        moved: interiorMoved, of: max(interiorDiscovered, interiorMoved))
                }
                let from = source.isEmpty ? straggler.name : "\(source)/\(straggler.name)"
                let to = "\(target)/\(straggler.name)"
                if straggler.isDirectory {
                    try await moveFolder(remote: remote, source: from, target: to, capability: capability)
                } else {
                    try await environment.moveServerSide(
                        remote: remote, sourcePath: from, targetPath: to)
                    interiorMoved += 1
                    interiorBytesMoved += max(0, straggler.size)
                    publishInteriorProgress()
                }
            }
            // A beat before re-reading: an object store can answer LIST from
            // a moment before its own deletes, and re-listing instantly just
            // returns the same stale answer and calls it a lack of progress.
            try? await Task.sleep(nanoseconds: Self.nanoseconds(timing.sweepSettle))
            remaining = try await listAllowingMissing(remote: remote, path: source)
            // No progress means re-listing is not going to help; stop rather
            // than spin.
            if remaining.count >= before { break }
        }
        // RECONCILE WHAT IS LEFT AGAINST THE DESTINATION.
        //
        // A move is a copy followed by a delete. When the copy lands and the
        // delete does not — a dropped connection at the wrong instant, or an
        // object store answering LIST from a moment ago — the item is at BOTH
        // paths, and re-moving it achieves nothing: its source read succeeds,
        // its copy is a no-op, and the listing keeps returning it. That is
        // what left ‘…/thumbs/…/1c/c6’ holding two files after 1,237 items had
        // moved, and no number of sweeps could have cleared it.
        //
        // So each straggler is compared with the destination by NAME AND SIZE.
        // Same name, same bytes, already there: the copy is complete and the
        // source copy is the leftover — removing it is finishing the move, not
        // choosing between two copies. Anything else is left exactly where it
        // is and reported.
        if !remaining.isEmpty {
            let atTarget = (try? await listAllowingMissing(remote: remote, path: target)) ?? []
            let matched = Dictionary(
                atTarget.map { ($0.name, $0.size) }, uniquingKeysWith: { a, _ in a })
            var unresolved: [String] = []
            for item in remaining {
                guard !item.isDirectory,
                      let size = matched[item.name], size == item.size else {
                    unresolved.append(item.name)
                    continue
                }
                let stale = source.isEmpty ? item.name : "\(source)/\(item.name)"
                do {
                    try await environment.delete(
                        remote: remote, path: stale, isDirectory: false)
                } catch {
                    guard Self.describesAMissingObject(error) else {
                        unresolved.append(item.name)
                        continue
                    }
                }
            }
            remaining = try await listAllowingMissing(remote: remote, path: source)
            if !remaining.isEmpty, !unresolved.isEmpty {
                throw ReshapeError.folderNotEmptyAfterMerge(
                    folder: source, names: unresolved.sorted())
            }
        }

        guard remaining.isEmpty else {
            throw ReshapeError.folderNotEmptyAfterMerge(
                folder: source, names: remaining.map(\.name).sorted())
        }
        // The folder may already be gone — emptying it can remove it. Deleting
        // what is not there is the outcome we wanted, not an error.
        do {
            try await environment.delete(
                remote: remote, path: source, isDirectory: true)
        } catch {
            guard Self.describesAMissingDirectory(error) else { throw error }
        }
    }


    /// A listing that treats "this directory is not there" as an EMPTY answer
    /// rather than as a failure.
    ///
    /// Moving the last item out of a folder can make the folder itself
    /// disappear — rclone removes empty directories on some backends, and
    /// pcloud reports the subsequent listing as `Directory does not exist.
    /// (2005)`. That is the SUCCESS case: everything moved. Letting it throw
    /// turned a completed merge into "iCloud - Offsite stopped at step 1".
    ///
    /// Only absence is swallowed. A permission error, a dropped connection or
    /// a rate limit still throws, because those mean "I could not look" — and
    /// treating a failed look as an empty folder is exactly how a delete
    /// destroys something.
    private func listAllowingMissing(remote: String, path: String) async throws -> [DirectRemoteFile] {
        do {
            return try await list(remote: remote, path: path)
        } catch {
            guard Self.describesAMissingDirectory(error) else { throw error }
            return []
        }
    }

    /// True when an error says the directory is not there, in any of the
    /// phrasings the backends actually use.
    /// True when an error says the thing being moved — file or directory —
    /// is not there. Wider than `describesAMissingDirectory` because a move
    /// can fail on either, and narrower than "contains not found" because it
    /// must never swallow a failed look.
    /// Is the source really not there any more?
    ///
    /// The one honest way to know, used wherever "already moved" would
    /// otherwise be inferred from an error string. Costs one listing, and only
    /// on the failure path.
    ///
    /// A listing that itself fails answers FALSE — "I could not look" is not
    /// "there is nothing there", which is the rule this whole area keeps
    /// having to relearn.
    private func sourceHasGone(remote: String, path: String) async -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let entries: [DirectRemoteFile]? = await withCheckedContinuation { continuation in
            environment.listFiles(remote: remote, path: parent, onStart: nil) { result in
                switch result {
                case .success(let files): continuation.resume(returning: files)
                case .failure: continuation.resume(returning: nil)
                }
            }
        }
        guard let entries else { return false }
        return !entries.contains { $0.name == name }
    }

    nonisolated static func describesAMissingObject(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        // "failed to list directory" is NOT in this list, and its removal is
        // the point. It is what the Go binding says when it could not READ
        // something — and treating that as "the item is already gone" marks a
        // file moved while it is still sitting at the source and has never
        // arrived at the destination. That is how ‘TriAddCore-Swift.h’ and
        // ‘module.modulemap’ came to be counted as moved, skipped by the
        // sweep, and then reported as unreconcilable leftovers.
        //
        // Nothing here infers absence from a failure to look. Where absence
        // actually matters, `sourceHasGone` goes and checks.
        return describesAMissingDirectory(error)
            || text.contains("object not found")
            || text.contains("source not found")
    }

    nonisolated static func describesAMissingDirectory(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        // DIRECTORY-SPECIFIC ONLY. A bare "not found" would also match a
        // missing remote, a bad path, or an object error — and this answer
        // feeds a delete. Treating "I could not look" as "there is nothing
        // there" is precisely how a sweep destroys something.
        return text.contains("directory does not exist")   // pcloud (2005)
            || text.contains("directory not found")
            || text.contains("couldn't find directory")
            || text.contains("no such directory")
    }

    private func setEngine(_ name: String) {
        guard var progress = repairProgress else { return }
        progress.engine = name
        repairProgress = progress
    }

    /// Publish the step's accumulated interior totals.
    private func publishInteriorProgress(rate: Double? = nil) {
        // Sample first, so the rate reflects this update rather than the last.
        let now = Date()
        interiorRateSamples.append((at: now, bytes: interiorBytesMoved))
        interiorRateSamples.removeAll { now.timeIntervalSince($0.at) > Self.rateWindow }

        guard var progress = repairProgress else { return }
        progress.childrenMoved = interiorMoved
        progress.etaSeconds = interiorETA
        progress.errorCount = interiorErrors
        // Never let the total sit below what has already been moved: the count
        // is discovered as the walk descends, and a bar past its own end reads
        // as broken.
        // Zero means "not known", not "nothing to do".
        progress.childrenTotal = interiorDiscovered > 0
            ? max(interiorDiscovered, interiorMoved) : 0
        progress.bytesMoved = interiorBytesMoved
        progress.bytesKnown = interiorBytesKnown > 0
            ? max(interiorBytesKnown, interiorBytesMoved) : 0
        // rclone's own figure when it is doing the work; ours otherwise.
        progress.bytesPerSecond = rate ?? currentInteriorRate()
        repairProgress = progress
    }

    /// Bytes per second across the sample window, or nil when the window is
    /// too short to mean anything. Deliberately silent rather than wrong: a
    /// figure computed from a 0.2-second span is noise wearing a unit.
    private func currentInteriorRate() -> Double? {
        guard let first = interiorRateSamples.first, let last = interiorRateSamples.last else { return nil }
        // Nothing has moved for a whole window: the honest rate is "unknown",
        // not the last one that happened to be true.
        guard Date().timeIntervalSince(last.at) <= Self.rateWindow else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= 2 else { return nil }
        let delta = last.bytes - first.bytes
        guard delta > 0 else { return nil }
        return Double(delta) / span
    }

    /// Begin interior accounting for a step, and clear the last one's.
    ///
    /// Step-scoped, so it is reset HERE — at the step boundary — and never
    /// inside `moveFolder`, which calls itself.
    private func beginInteriorProgress() {
        interiorMoved = 0
        interiorBytesMoved = 0
        interiorBytesKnown = 0
        interiorETA = nil
        interiorErrors = 0
        interiorRateSamples.removeAll()
        interiorTicker?.cancel()
        let tick = timing.interiorTick
        interiorTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.nanoseconds(tick))
                guard let self, !Task.isCancelled else { return }
                guard self.repairProgress != nil else { return }
                self.publishInteriorProgress()
            }
        }
        // The step's folder is itself one known item — the one thing we are
        // certain about before any listing. Expanding a folder trades it for
        // its children (`+= children.count - 1`), and that arithmetic only
        // balances at the outermost level if it started at one.
        interiorDiscovered = 1
        guard var progress = repairProgress else { return }
        progress.childrenMoved = nil
        progress.childrenTotal = nil
        progress.bytesMoved = nil
        progress.bytesKnown = nil
        progress.bytesPerSecond = nil
        progress.etaSeconds = nil
        progress.errorCount = 0
        repairProgress = progress
    }

    /// Prove an operation happened by looking, not by trusting its return.
    ///
    /// For a move that means BOTH halves: present at the target and gone from
    /// the source. "Present at the target" alone would accept a copy that never
    /// removed its source (two divergent trees); "gone from the source" alone
    /// would accept a delete that never landed anywhere.
    private func verify(_ operation: ICloudDestinationReshape.Operation, remote: String) async throws {
        switch operation.kind {
        case .createCloudDocsFolder:
            // AN EMPTY DIRECTORY IS NOT UNIVERSALLY OBSERVABLE.
            //
            // On object stores there is no such thing as an empty directory —
            // `mkdir` is a no-op and the folder appears only once something is
            // inside it — and even on backends that do keep them, a parent
            // listing taken immediately after the create can still be served
            // from rclone's cache. Failing here on either is a false negative:
            // it stopped the repair at "step 1 of 28: Creating the iCloud Drive
            // folder" on a destination where nothing was wrong.
            //
            // So: look, retry briefly, and if it is still not visible say so in
            // the record and carry on. The very next step MOVES something into
            // this folder and verifies THAT for real — which is a stronger
            // proof than this one could ever be, and it cannot be faked by a
            // stale listing.
            let parent = parentPath(of: operation.sourcePath)
            let name = lastComponent(of: operation.sourcePath)
            for attempt in 0..<3 {
                let entries = (try? await list(remote: remote, path: parent)) ?? []
                if entries.contains(where: { $0.name == name && $0.isDirectory }) { return }
                if attempt < 2 { try? await Task.sleep(nanoseconds: Self.nanoseconds(timing.createVisibilityRetry)) }
            }
            note("‘\(operation.sourcePath)’ is not visible yet after being created. Some storage cannot show an empty folder at all, so this is not treated as a failure — the next step moves something into it and checks that instead.")
        case .setAsideDuplicate, .setAsideSystemFile, .demote, .promote:
            guard let target = operation.targetPath else {
                throw ReshapeError.malformedOperation(operation.id)
            }
            let targetName = lastComponent(of: target)
            let targetEntries = try await list(remote: remote, path: parentPath(of: target))
            guard targetEntries.contains(where: { $0.name == targetName }) else {
                throw ReshapeError.notFoundAfterOperation(target)
            }
            let sourceName = lastComponent(of: operation.sourcePath)
            let sourceEntries = try await list(remote: remote, path: parentPath(of: operation.sourcePath))
            guard !sourceEntries.contains(where: { $0.name == sourceName }) else {
                // AN EMPTY DIRECTORY IS NOT A SECOND COPY.
                //
                // "Two copies may exist and nothing will be deleted to resolve
                // that" is the right thing to say about a folder that still
                // holds files. Said about an emptied husk that a backend
                // declined to remove, it is simply false, and it is the most
                // alarming sentence in the app: it tells the owner of a backup
                // that their data may have forked when it has not.
                //
                // A failed LOOK is not an empty folder, so a listing that
                // throws leaves the stronger wording in place — the same rule
                // that governs every delete decision in this file.
                let leftovers = try? await listAllowingMissing(
                    remote: remote, path: operation.sourcePath)
                if operation.isDirectory, let leftovers, leftovers.isEmpty {
                    throw ReshapeError.emptySourceRemains(
                        source: operation.sourcePath, target: target)
                }
                throw ReshapeError.sourceStillPresent(source: operation.sourcePath, target: target)
            }
        case .removeAppsFolder:
            let name = lastComponent(of: operation.sourcePath)
            let entries = try await list(remote: remote, path: parentPath(of: operation.sourcePath))
            guard !entries.contains(where: { $0.name == name }) else {
                throw ReshapeError.sourceStillPresent(source: operation.sourcePath, target: operation.sourcePath)
            }
        }
    }

    /// Every listing this file takes — the dry run's, the merge walk's, the
    /// verifications — goes down the concurrent lane.
    ///
    /// They are all single-directory reads that stand alone, and putting them
    /// on the serial queue meant the whole window stopped whenever a backup run
    /// was enumerating a destination tree: "waiting for ‘PCloud Syncs:iCloud
    /// Drive’ to finish", for as long as that took. The wait machinery in
    /// `boundedList` stays as a backstop for the case where the lane itself is
    /// saturated, but it should now be rare rather than routine.
    private func list(remote: String, path: String) async throws -> [DirectRemoteFile] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[DirectRemoteFile], Error>) in
            environment.listFiles(remote: remote, path: path, onStart: nil) { result in
                continuation.resume(with: result)
            }
        }
    }

    // MARK: Small helpers

    private func pause(_ sync: ScheduledSync) {
        guard sync.isEnabled else { return }
        var updated = sync
        updated.isEnabled = false
        environment.updateScheduledSync(updated)
    }

    private func parentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<slash])
    }

    private func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    private func note(_ line: String) {
        log.append(line)
        print("☁️ [reshape] \(line)")
    }

    enum ReshapeError: LocalizedError {
        case malformedOperation(String)
        case notFoundAfterOperation(String)
        case sourceStillPresent(source: String, target: String)
        /// The move finished and the source folder is EMPTY, but the backend
        /// would not remove the folder itself. Distinct from
        /// `sourceStillPresent` because the two need opposite reactions: this
        /// one is cosmetic and safe to clear by hand, that one is not.
        case emptySourceRemains(source: String, target: String)
        case appsFolderNotEmpty([String])
        /// The user pressed Cancel part-way through a child-at-a-time merge.
        /// Everything already moved stays moved; a second Repair resumes.
        case cancelledMidMerge(moved: Int, of: Int)
        /// A folder still had contents after its items were moved and the
        /// leftovers swept. NOT `appsFolderNotEmpty`: that one is about the
        /// ‘Apps’ folder specifically, and reusing it made the failure card say
        /// "the ‘Apps’ folder still contains mail_helper.php" about a folder
        /// eight levels down that is not Apps.
        case folderNotEmptyAfterMerge(folder: String, names: [String])

        var errorDescription: String? {
            switch self {
            case .malformedOperation(let id):
                return "the step ‘\(id)’ had no destination"
            case .notFoundAfterOperation(let path):
                return "‘\(path)’ was not there afterwards, so the move cannot be treated as done"
            case .sourceStillPresent(let source, let target):
                return "‘\(source)’ is still there after being moved to ‘\(target)’ — two copies may exist and nothing will be deleted to resolve that"
            case .emptySourceRemains(let source, let target):
                return "everything moved to ‘\(target)’, but the now-empty folder ‘\(source)’ could not be removed. Nothing is duplicated and nothing is lost — the folder is empty. Retry tries the removal again; deleting it yourself in your storage provider is also safe."
            case .folderNotEmptyAfterMerge(let folder, let names):
                let shown = names.prefix(5).joined(separator: ", ")
                let more = names.count > 5 ? " and \(names.count - 5) more" : ""
                return "‘\(folder)’ still contains \(shown)\(more) after its contents were moved, so it was left in place rather than deleted. Nothing was lost — those items are still at the old path. Retry re-reads the destination and moves what is left."
            case .cancelledMidMerge(let moved, let total):
                return "Stopped after moving \(moved) of \(total) items. Nothing was lost — every item already moved stays where it was put, and pressing Repair again continues from there."
            case .appsFolderNotEmpty(let names):
                return "the ‘Apps’ folder still contains \(names.joined(separator: ", ")), so it will not be removed"
            }
        }
    }
}

#if DEBUG
extension ICloudReshapeRunner {
    /// Test seam: puts the runner in a given state without running a probe, so
    /// the merge window can be hosted in every phase (probing, ready with
    /// repairable and skipped destinations, running, failed, finished).
    @MainActor
    func installStateForTesting(
        phase: Phase,
        candidates: [Candidate] = [],
        log: [String] = [],
        probeRows: [ProbeRow] = [],
        sizing: SizingProgress? = nil,
        repairProgress: ICloudDestinationReshape.RepairProgress? = nil,
        lastProbedAt: Date? = nil
    ) {
        self.phase = phase
        self.candidates = candidates
        self.log = log
        self.probeRows = probeRows
        self.sizing = sizing
        self.repairProgress = repairProgress
        self.lastProbedAt = lastProbedAt
    }
}
#endif

#endif
