# Photos & Theater mirrors

A **mirror** is another copy of a linked Photos or Theater folder, kept on a
different backend: a NAS on the home LAN and a cloud bucket, an external drive
and a NAS, and so on. Mirrors are not extra sources. The library shows one
logical copy of every file, and each read goes to whichever copy is reachable
and fastest from where the device is right now.

Before mirrors existed, the only way to keep two copies was to link both
folders, and then every photo and every title showed up twice.

## Using it

Photos: **Library Options › Mirrors…**. Theater: **Sources › Mirrors…**.

- **Add Mirror › Choose a Folder…** picks a remote, then the folder on it that
  holds the same files.
- **Add Mirror › Use a linked folder** turns a folder that is already linked
  separately (the duplicate) into a mirror. The duplicate entries disappear
  on the next scan. Favorites, ratings and albums set on the *duplicate's*
  copies don't carry over; the primary folder's do.
- Each copy shows its live status: reachable with its measured latency, not
  reachable from here, or not checked yet. **In use** marks the copy that
  reads go to right now. **Check Speeds** measures every copy again.
- Unlinking a folder also unlinks its mirrors.

The mirror config roams to your other devices through iCloud, including
Apple TV.

## How it works

Code: `EnterSpaceShared/MediaMirrors/`, UI in `EnterSpace/MediaMirrors/`,
stream failover in MediaStream ≥ 2.16.0 (`RCStreamRouting`).

### Identity: the primary's coordinates

Every merged file is indexed under the **primary** folder's remote and path,
whichever copy it was actually found on. Everything already keyed by
remote+path keeps working and never changes identity when a different copy
happens to be the fast one: watch history, Fix-match overrides, offline
downloads, thumbnail caches and the Photos index. Routing to a different copy
happens only at read time.

### Merging (`MediaMirrorMerge`)

1. The same path relative to each mirror root is the same item.
2. Otherwise, a file found on only one copy is matched to an item on another
   copy with the same file name (case-insensitive) and byte size, but only
   when that match is unambiguous on both sides. This covers a mirror whose
   folders were reorganised.
3. The largest copy wins, then the newest, then the primary. A copy with a
   different size counts as not holding the item, so a stream is never routed
   to a truncated or partial file. rclone's `*.partial` in-progress files are
   ignored.

The merge also produces **availability**: for each listed copy, the items it
doesn't hold, plus remapped paths from rule 2. The router uses it to skip
copies that lack a file (partial mirrors). It is persisted per group in the
app-group caches (`Library/Caches/MediaMirrors/`).

### Copies that can't be reached (`MirroredMediaSourceListing` / `MirroredTheaterListing`)

Scans list every copy at the same time. A copy that can't be listed is
replaced by its **last successful listing** (a snapshot in the same caches
folder), never by "empty". Treating an unreachable mirror as empty would make
the scanners prune every item only it holds, and those items would flicker
back in at home. A listing fails only when no copy can be listed and there is
no snapshot, exactly like an unreachable folder without mirrors.

### Ranking (`MediaMirrorHealth`)

Health is tracked per **remote**:

- Latency comes from an rclone `operations/stat` probe on the folder (6 s
  timeout).
- A failed read or probe puts the remote into exponential backoff: 5 s, 10 s,
  20 s and so on, capped at 3 minutes.
- Reachable remotes rank by latency. Two remotes within 1.35× of each other
  keep their configured order, so near-equal backends don't flap. Untested
  remotes come next, then failed ones. A failed copy is still tried last,
  because the only copy, maybe flaky, beats nothing.
- Real reads clear a remote's failure state, but their time-to-first-byte is
  *not* used for ranking. Only the copy in use would collect those samples,
  and they are much larger than a stat round trip, so the ranking would flap
  to whichever copy was idle.
- Any network change (Wi-Fi ↔ cellular, joining or leaving a LAN), seen by
  `NWPathMonitor`, forgets all measurements and probes again.

### Failover mid-read

- **Video (Theater, Photos videos, any AVPlayer stream):**
  `MediaMirrorBootstrap` installs the router into MediaStream's
  `RCStreamRouting`. The stream loader (MediaStream ≥ 2.17's read-ahead
  engine) reads each file through a few long-lived connections and asks for
  the candidate URLs when it opens one. If a connection fails (transport
  error, an HTTP error status, or a stall longer than 15 s while another
  copy exists), it continues from the same byte on the next copy. AVPlayer's
  pending requests are still waiting and never see the drop.
- **One-shot reads** (thumbnails, EXIF and metadata prefixes, panoramas,
  `.nfo` files, the deep-scan reads) go through `RCStreamRouting.data(for:)`
  or `MediaMirrorListingCore.withFailover`, which try each copy in turn.
- **Byte streams and offline downloads** start from the preferred copy
  (`MediaMirrorRouter.preferred`). The offline downloader reports a failed
  window, so its retry resolves to another copy.

## Limits

- Copies must be byte-identical: the same file at the same size. Mirrors of
  *transcoded* media aren't the same content, and their sizes keep them
  apart.
- The Theater and Photos `.enterspace/` caches publish to and pull from the
  primary folder only.
- Writes (album edits, which write sidecars, and deletes) still go to the
  **primary** folder only. When the primary can't be reached, the edit fails
  and says so. Keep the mirrors current with an Enter Space sync job from
  the primary.
