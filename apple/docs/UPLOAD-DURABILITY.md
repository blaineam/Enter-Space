# Upload durability on the FSKit volume

What "the copy is finished" means for a file written to the Enter Space volume, what the person
can see while it uploads, and what happens when an upload fails. Code: rclone fork
`librclone/vfsbridge/durability.go` (branch `upload-durability`) and, in this repo,
`EnterSpace/Utilities/UploadQueueMonitor.swift`, `EnterSpace/Views/UploadQueueRow.swift`,
`EnterSpace/Utilities/FSKitStreamingWrites.swift` and `EnterSpaceFSKit/BridgeClient.swift`.

## The problem

With the volume's cache in `CacheModeFull`, a write lands in a local cache file and uploads in the
background, so a copy can be reported finished while the bytes are only on this Mac. Two things made
that worse than it looked:

1. The bridge set rclone's write-back delay to **0**, which makes rclone upload *inside* `close(2)`
   (`Item.Close` treats `WriteBack <= 0` as synchronous). That bypassed the upload queue: a failed
   upload was **not retried and not visible**. The file sat dirty in the cache until the next
   launch. A big file's close blocked for the whole upload with nothing to show for it.
2. A close that waited longer than the module's timeouts was cut off while the upload carried on.

## The platform limit that shapes everything

FSKit fails a volume operation that runs past **about 20 seconds** (EIO). `BridgeClient` keeps its own
request timeout under that so the module reports the timeout itself. So a `close` **cannot** wait as
long as a big upload takes. Whatever is built has to work inside that.

## What it does now

| | Before | Now |
|---|---|---|
| Upload path | inline in `close(2)` (write-back 0) | write-back **queue** (1 ms delay), retried with backoff, visible |
| `close` of a written file | blocked for the whole upload, then cut off at 10 s | waits for **that file's** upload for up to **12 s**, then returns |
| Upload finishes inside 12 s | success (when it fit the timeout) | success, and the bytes are confirmed on the remote |
| Upload takes longer | ETIMEDOUT from the module, upload continues | `close` succeeds, file stays queued and shown as **uploading**; "Upload finished" notification when it lands |
| Upload keeps failing | file stranded until next launch | `close` fails with **EIO** after 3 tries; the file **stays queued and retrying**; visible; can be rescued |
| Retry timing | none (hot loop at delay 0) | 1 s, 2 s, 4 s … up to 5 min |
| Copy racing ahead of uploads | unlimited | held back while more than 512 MiB of closed files wait to upload (per-call cap, never fails a copy) |

A copy of a large file to a **buffered** remote is therefore *accepted* at the 12 s mark, not finished.
The popover, the menu bar icon and the "Upload finished" notice say what is still going. Only streaming
writes (below) let a large file block honestly.

## What the person sees

- **Menu bar icon**: turns while files are uploading, shows speed and what is left beside it, and a
  warning mark if a file keeps failing. Settings → System → Menu Bar Icon → "Files still uploading from
  the volume" (on by default).
- **Popover row**: "Uploading 3 files · 840 MB left · 4.1 MB/s", expandable to each file's state.
  Takes no space when nothing is waiting.
- **Quit guard**: quitting with files still uploading asks: *Wait, Then Quit* / *Quit Anyway* / *Cancel*.
  Files left in the queue finish at the next launch (the cache re-queues every dirty file when it
  starts, `vfscache.Cache.reload`). A shutdown, restart or logout is never held up.
- **Upload finished**: a notice when uploads that ran 20 s or longer complete.

## When an upload fails

The bridge retries with backoff. A file that has failed three times is *failing*. The app raises the
notification only when a file is failing **and the network has been up for two minutes** (so a passing
outage doesn't count), once per set of files and again after six hours if still stuck. The notification
and the popover offer **Save Copies**: the pending files are copied out of the cache to a folder as
`<remote>/<path>`, folder structure and modification time kept, never overwriting (a numbered copy
instead). Copying leaves the file queued, so nothing is lost if it uploads a moment later. A file that
is only partly in the cache (an in-place edit of a file that was never fully downloaded) cannot be
saved on its own and is reported as skipped.

## Streaming writes (per remote, off by default)

Remote context menu → Finder Integration → **Stream Writes**. The volume writes straight to the remote
(`CacheModeOff`): the writer is held to the upload's pace (a 2 MiB read-ahead scoped to that volume),
so when the copy finishes the data is there, and `close` only finalises. That is the one way a large
file can report a truthful finish inside FSKit's limit.

It costs what streaming costs:

- Needs a backend that can upload without knowing the size first (`PutStream`: Drive, Dropbox, B2, S3,
  SFTP, WebDAV, Box, local). pCloud, OneDrive and Mega do not have it, so rclone would only spool the
  whole file to a temp file; the bridge keeps the normal mode for them and the status says so.
  A crypt remote streams only if what it wraps does.
- A file is written start to end. A **new file** and an **overwrite** (FSKit truncates to 0, then
  writes) work. An **in-place edit** of a file that has content is refused at the first write and the
  remote file is left untouched; so is a write that skips ahead.
- There is no local copy to retry from: a streaming upload that fails fails the copy at once, visibly.
- Each write is held to the upload's pace, so on a very slow link a single write can exceed FSKit's
  limit. This needs on-device verification (below).

Applying the change removes the remote from the volume and adds it back (the bridge flushes anything
pending first), which ends transfers in progress on that remote.

## File Provider

Nothing to add: it already works this way. `createItem` and `modifyItem` call their completion handler
only **after** the upload finishes, report real byte progress through the `Progress` they return (the
system shows it), return a retryable error on failure so the system keeps the local file and offers a
retry, and record `pending`/`uploaded`/`failed` in the `UploadLedger` that other apps (Sami) read. The
system owns the staged file, so nobody is left with files in limbo.

## Verification status

Verified:
- **Go** (fork `vfsbridge`, `gomobile`, `writeback`): confirmed close waits for its upload; a close does
  not wait past its limit; a failing upload fails the close with EIO, stays queued, backs off, and
  uploads by itself when the remote returns; rescue keeps folder structure and never overwrites;
  the queue is visible during an upload; writes are held back by a backlog; closing one of two
  handles does not wait; streaming holds the writer to the upload's pace (3.0 s for 300 KiB at
  100 KiB/s, against an instant buffered write); overwrite replaces; in-place edits and skipped-ahead
  writes are refused without touching the file.
- **Swift** (`UploadQueueMonitorTests`, `BridgeClientTests`): the bridge's exact JSON decodes, phases,
  summaries, polling cadence, notification gating (network stability, no repeats, new files),
  speed counted from queued files only, recovery folder, quit advice, the close timeout (>12 s, <20 s).
  The whole app and its extensions build for macOS.

**Not verified end to end:** the FSKit volume on a real mount (a copy through Finder with the new
close behaviour, streaming writes through FSKit's real write sizes, the quit prompt, the menu bar
rendering). The fork branch has to be merged and the xcframework rebuilt first; run
`Scripts/fskit-tests` on a test variant, and a manual Finder copy of a large file to a streaming
remote and to pCloud.

## Landing it

1. Merge fork branch `upload-durability` into fork `main` (Xcode Cloud clones the fork at HEAD, so the
   app must not land first: it calls the new gomobile exports).
2. Rebuild `rclone.xcframework` (`EnterSpaceShared/rclone/build-rclone.sh`).
3. Merge this branch. Release notes are in `changelog.txt`.
