# Keep Offline in the Files app and the Finder

How the File Provider extension (`EnterSpaceFiles`) serves Keep Offline content
when a remote cannot be reached (reading), and how changes made while it is
unreachable reach the service afterwards (the second half of this document).

## Where things live

| What | Where | Owner |
| --- | --- | --- |
| Pin registry `pins.sqlite`, mirrors `mirrors/<pin-uuid>/` | `<app group>/Library/Application Support/OfflineFiles` | the app (only writer) |
| Stable key (KEK) for both | Keychain (when-unlocked), copy in App Group defaults, copy in iCloud KVS | the app mints it |
| Last complete listing per folder, and which folders the system holds | `<app group>/Library/Application Support/fpe-folder-snapshots` | the extension |

Builds through 7.7.1 kept the mirrors in the app's own container, which no
extension can read. `OfflineMirrorLocation.resolve` moves that directory once
with a single `rename(2)`: atomic, instant at any size, never a copy, never a
delete. If the rename is refused the app keeps using the old directory and the
extension has nothing to serve. A unit-test host never moves anything (a macOS
test host runs as the production app).

## The extension only reads

`OfflineMirrorReader` (EnterSpaceShared) opens the registry and a mirror
READ-ONLY (`EncryptedSQLiteStore(readOnly: true)`), uses them, and closes them:

- nothing is created, repaired or re-wrapped, and no key is minted
  (`StableLocalDBKEK.existingKEKSource`: Keychain, then the App Group copy);
- no connection stays open, so the extension is never suspended holding a lock
  on a shared-container file (0xdead10cc);
- a folder is listed by streaming the mirror index one row at a time
  (`OfflineMirrorStore.forEachEntry`), a file is written by streaming its sealed
  4 MiB chunks into the provider's temp file. The sealed chunk is mapped, not
  read, so one decrypt costs about 4 MiB. One decrypt at a time on iOS.

Locked device: after the first unlock since boot, the App Group copy of the key
and the mirror files are readable, so offline content works with the screen
locked. Before first unlock nothing is readable; the extension answers as it
did before this feature (a retryable error).

## When the mirrors are used

Only after the remote was tried and could not be **reached**
(`FileProviderLogic.isRemoteUnreachable`). A remote that answers "not found",
"forbidden" or "sign in again" is believed; a stale mirror never contradicts it.
Network wording wins over auth wording, because an offline OAuth remote fails
while refreshing its token.

Three things make that usable, because rclone retries an unreachable remote for
minutes before it gives up (about 150 seconds in the end-to-end suite):

- **Grace period.** For a folder or file the mirrors can answer, the remote gets
  8 seconds to start answering (1.5 seconds when the device reports no network
  path at all), then the mirror answers. Whichever side speaks first owns the
  operation (`OfflineRaceObserver` for listings, one shared mirror attempt for
  downloads); the loser is dropped and never recorded as what the system holds.
- **Short memory** (`FileProviderLogic.ReachabilityMemory`, 30 seconds). After a
  remote failed as unreachable, listings and downloads for it are answered
  without asking it again: from a mirror, or with the same retryable error.
  After a remote was only slow, only mirrored content skips it. Without this,
  operations stuck on the dead remote held up the folders the mirrors could
  answer at once. Any answer from the remote ends the window.
- **No Swift-concurrency timers.** The timers and mirror reads run on a
  dispatch queue: the extension's blocking rclone calls occupy the cooperative
  pool, and a `Task.sleep` there did not wake until they gave up.

On macOS the extension lists through the app's local rclone server when it is
running, and that path reports only "no such item" or "server unreachable". Both
listing paths now carry what rclone said (`RemoteFiles.rcloneErrorTextKey`).

- `enumerateItems` for a folder: `OfflineServing.enumerate`.
- `fetchContents` for a file: `OfflineServing.fetch`.
- `item(for:)` for a file the listing cache does not know: the mirror's size
  and version, instead of a synthetic item.
- Working-set change scan for a tracked folder: children only the mirror knows
  are reported as additions (`FolderChangeTracker.offlineAdditions`).

Identifiers are built exactly as online: the container's identifier plus the
child's name. Mirror lookups try the composed and decomposed spelling of a path.

## Nothing unpinned may disappear

A completed `enumerateItems` replaces what the system holds for that folder. A
listing made from the mirrors alone is partial, so handing it to a folder the
system already knows would drop every unpinned child and its downloaded copy.
`FileProviderLogic.offlineFolderListing` decides:

1. The folder's last complete listing is stored (FolderChangeStore snapshot):
   answer with that listing plus what only the mirror has. Complete; every item
   keeps the version it was last listed with.
2. No stored listing, and the system is KNOWN never to have listed the folder:
   answer with the mirror's listing. It is recorded as the folder's snapshot, so
   the next check against the service reports what the service has beyond it.
3. Otherwise: fail the listing as before. The system keeps what it has, and
   files in it that are kept offline still open.

"Known never listed" comes from `listed-folders.bin`: 8 bytes per folder that
was handed a complete listing, trusted only once `listed-folders.seeded` exists.
The seed is the system's own list of materialized folders
(`FolderChangeTracker.seedListedFolders`), taken once per domain. Removing the
domain clears both files. This matters because an app update does not remove the
domain but does change the sync anchor, so every known folder is enumerated
again after an update.

A file served from its mirror at a version other than the one last listed
updates the folder's stored listing (`noteServedOffline`), so the next check
against the service sees a difference and the newer copy is fetched.

## Changes made while a remote is unreachable

The SYSTEM holds an offline change: the edited bytes and the pending operation
are in its database, and it runs `createItem` / `modifyItem` / `deleteItem`
again until one succeeds. The extension adds three things.

**A journal** (`EnterSpaceShared/OfflineChangeJournal.swift`,
`<app group>/Library/Application Support/OfflineChanges/journal.sqlite`,
encrypted under the offline-files key, rows sealed, key column a SHA-256). It
never holds file contents. An operation that fails in a way the system retries
gets an entry: kind, identifier, the version it was based on, when it was first
tried, attempts, last error. Success removes it. A run that finds a pending
entry is a REPLAY. A replay interrupted mid-upload leaves the entry, so the next
run is a replay too. The extension is the only writer and opens the store per
operation; with nothing journaled no store is opened at all. Without the key
(the app has not run on this device) the journal does nothing and operations
behave as before.

**Replay rules** (`OfflineReplay`, pure and unit tested). Only replays get
them; a first attempt behaves as it always did.

| Replayed | The service now has | Result |
| --- | --- | --- |
| create | nothing of that name | upload |
| create | the same size and date as the local file | already uploaded by an interrupted run: report success |
| create | anything else of that name | upload under a conflict name, keep both |
| edit | the same size and date as the local file | already uploaded: report success |
| edit | a version other than the journaled base | existing conflict copy path: the edit is uploaded beside it, the original path keeps the service's version |
| rename | something else at the new name | rename to a conflict name |
| delete (file) | a version other than the journaled base | refused (`deletionRejected`); the item comes back |
| delete (folder) | a child the system never listed, a file modified after the delete was first tried, or more than 20,000 entries | refused |

The base used is the JOURNALED one. `item(for:)` answers from the journal for an
item with a change waiting, then from what is on disk (the version of the last
upload, the folder's last listing), before falling back to a synthetic item
whose version is "now": the in-memory cache forgets after five minutes, and a
synthetic version adopted by the system made every replay look like a conflict.
A refused delete stays on record, because the system re-sends it with the same
stale base; a delete the user makes after the item came back carries the new
version and goes through.

**Never guessing what the service holds.** Two things found by the end-to-end
suite, both older than this feature:

- rclone's file-info call answers "does not exist" for ANY failure, an
  unreachable service included. A save made in the seconds after a service came
  back was therefore uploaded with no conflict check, over a change made on the
  service. Every check now confirms a "does not exist" with a second call that
  only swallows not-found (`DirectRcloneInterface.confirmMissingSync`); if the
  service cannot be asked, the edit is left waiting.
- When the service went away right after an upload finished, the version could
  not be read back and the extension reported "now" as the version. The system
  took that as its base, and the next save or delete read the service's
  unchanged copy as someone else's change. The system now gets the uploaded
  file's own date, and the journal keeps an `unconfirmedUpload` record (size,
  file date, the time the upload ran). A later check that finds the service's
  copy matching that record treats it as unchanged, including on services that
  stamp files with their arrival time (plain WebDAV).

**Retry.** `signalErrorResolved` for the "not connected" errors, sent by the
extension when a remote with changes waiting answers any operation, and by the
app (`OfflineChangesModel`) at launch, on coming forward, when the network path
returns, and in the background refresh tasks. With the app not running, replay
waits for the system's own retry or for the extension to be started by any
other request.

**In the app.** Settings › Offline Files shows what is waiting (with Try Now)
and what ended as kept-both or refused (dismissable).

Not covered: an interrupted replay on a service that stamps arrival time is
not recognised as already uploaded (the edit is then kept as a conflict copy,
nothing is lost); a MOVE to another folder has no destination check on replay; a
package document replays as a whole-tree upload with no conflict copy; the Keep
Offline mirror is not updated by an offline edit until its next sync, so the
in-app browser shows the old copy offline; two files of the same size saved in
the same second are indistinguishable to the "already uploaded" rule.

## Limits

- Document packages (`.pages`, `.rtfd`, ...) kept offline are not served: a
  package is fetched as a folder tree from the remote.
- FSKit volumes go through the app's rclone VFS bridge and do not use the mirrors.
- A folder with nothing kept offline in or below it still waits for rclone to
  give up when the remote is unreachable (once per 30 seconds per remote; after
  that it fails at once until the window ends).
- A reachable remote that takes longer than the grace period to start answering
  gets the mirror's (possibly older) answer for kept-offline content; the next
  check against the service corrects it.

## Tests

- `EnterSpaceTests/FileProviderOfflineTests.swift`: listing builder, reader
  (read-only, streaming, wrong or missing key), read-only store, the move into
  the shared container, the listed-folder set, the listing decision, the
  unreachable classifier.
- `Scripts/fpe-tests` (`EnterSpace/FPESelfTest.swift`, the "offline:" steps):
  pins a folder, stops the backend, lists two levels and reads two files through
  the real extension, restarts the backend. The "offline changes:" steps create,
  edit, rename and delete with the backend down, change two files on the backend
  behind its back, restart it and check the result and the journal.
- `EnterSpaceTests/OfflineChangeJournalTests.swift`: the journal (encrypted at
  rest, interrupted replay, reader never writes) and every replay rule.
