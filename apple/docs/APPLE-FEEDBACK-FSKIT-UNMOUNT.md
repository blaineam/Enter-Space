# Apple Feedback — FSKit: a `mountSingleVolume` volume whose module has died cannot be unmounted

> **NOT PART OF THE REPORT.** File this third. Everything below the horizontal
> rule is the report body and can be pasted into Feedback Assistant as-is.
>
> Suggested Feedback Assistant classification:
> **Area:** Core OS → File Systems (FSKit)
> **Type:** Serious Bug — "Application crash / hang". (Finder, `mount` and
> `diskutil` hang machine-wide and recovery requires root.)
>
> Subject line to paste:
> `FSKit: a volume mounted via FSClient.mountSingleVolume cannot be unmounted once its module exits — fskitd's own force-unmount returns EPERM and LiveFS retries lookups indefinitely, hanging Finder machine-wide`
>
> **Do not add a claim that `FSResource.revoke()` is broken.** Clean teardown via
> `revoke()` has never been successfully measured here — every attempt was
> confounded by an unrelated failure. See "Deliberately not asserted" at the end
> and keep it that way.

---

## Summary

A single-volume FSKit file system mounted with
`FSClient.mountSingleVolume(resource:bundleID:options:completionHandler:)` is
mounted **by `fskitd`, as root** — the kernel records `f_owner = 0`.

If the module's backing process subsequently exits — crash, force-quit, or
RunningBoard terminating the extension — the volume is left in the mount table
with no live provider. From that point:

1. It cannot be unmounted by the application that requested the mount (uid 501).
   `unmount(2)` returns **EPERM**. This part is *correct*: `safedounmount()`
   permits unmount only by root or by the owning uid, and the owner is 0.
2. It cannot be unmounted by `diskutil`, which hangs for minutes and then
   reports `Unmount failed`.
3. **It cannot be unmounted by `fskitd` itself** — running as root, passing
   `MNT_FORCE` — which also returns EPERM. This is the core of the report: the
   daemon that created the mount as root cannot remove it.
4. LiveFS retries the failing lookup **indefinitely, with no give-up**, which
   hangs Finder and any process that touches the path.

The only recovery is `sudo umount -f <path>` or a reboot. Neither is available
to a sandboxed application, so a shipping app has no way to clean up after its
own crash.

## Environment

| | |
|---|---|
| macOS | **27.0 beta, build 26A5378n** |
| Hardware | Mac16,8 — Apple M4 Pro |
| Xcode | 26.6 (17F113) |
| SDK | macOS 26.5 |
| Module | `FSUnaryFileSystem` + `FSVolume`, packaged as an `.appex` with `FSShortName` |
| Resource | `FSGenericURLResource` |
| Entitlements | `com.apple.developer.fskit.mount` (app), `com.apple.developer.fskit.module` (extension) — both present and valid in the signature and the embedded profile |

The volume's data is served by a helper process reached over a local socket.

## Steps to reproduce

1. Build an `FSUnaryFileSystem` module whose volume is backed by an
   out-of-process data source. Package it as an `.appex` and enable it in
   System Settings → General → Login Items & Extensions → File System
   Extensions.

2. From the host application, mount it:

   ```swift
   let resource = FSGenericURLResource(url: URL(string: "myfs:volume")!)
   FSClient.shared.mountSingleVolume(
       resource: resource,
       bundleID: "com.example.App.FSKit",
       options: []
   ) { mountURL, error in /* mounts at /Volumes/<name> */ }
   ```

3. Confirm the mount is root-owned:

   ```c
   struct statfs *mnt; int n = getmntinfo(&mnt, MNT_NOWAIT);
   /* for the new entry: f_owner == 0 */
   ```

4. `kill -9` both the host application **and** the module extension process, so
   the volume has no provider. This simulates a crash.

5. Attempt to unmount by every available route, and observe `fskitd`'s own
   auto-eject in the log.

## Observed behaviour

```
$ umount "/Volumes/Enter Space"
umount(/Volumes/Enter Space): Operation not permitted

$ umount -f "/Volumes/Enter Space"
umount(/Volumes/Enter Space): Operation not permitted

$ diskutil unmount "/Volumes/Enter Space"
        ... hangs for minutes ...
Unmount failed for /Volumes/Enter Space

$ diskutil unmount force "/Volumes/Enter Space"
        ... hangs for minutes ...
Unmount failed for /Volumes/Enter Space
```

Mount-table state, from `getmntinfo(MNT_NOWAIT)`:

```
on      = /Volumes/Enter Space
from    = enterspace:bridge
type    = EnterSpaceFSKit
owner   = 0                      <- root, i.e. fskitd
fsid    = 805306485,24
flags   = 0x10200018             MNT_NOSUID | MNT_NODEV
                                 | MNT_IGNORE_OWNERSHIP | MNT_NOATIME
```

### `fskitd` cannot unmount its own root-owned mount

`fskitd` detects the provider's disconnection and runs its auto-eject, which
fails:

```
fskitd  -[mountEntry handleConnectionInterrupted]_block_invoke: interrupted
fskitd  xpc connection interrupted for auto eject me
fskitd  unmount for <private> with 0x80000 returned [1: Operation not permitted]
```

`0x80000` is `MNT_FORCE`. `fskitd` runs as root, and `f_owner` is 0, so the
`safedounmount()` ownership check should pass for it. That it nevertheless
returns EPERM suggests the auto-eject performs the unmount **in the requesting
client's credential context (uid 501) rather than in `fskitd`'s own** — that is,
FSKit mounts as root but ejects as the user, and therefore can never eject a
mount it made.

### LiveFS retries lookups forever

```
fskitd  lifs_getattr_send: Unable to find entry for index 9
fskitd  retrying lookup
fskitd  lifs_getattr_send: Unable to find entry for index 9
fskitd  retrying lookup
        ... repeating every ~1-10s, indefinitely, with no give-up ...
```

This unbounded retry loop is what blocks `getmntinfo(3)`, and therefore what
makes Finder hang when it refreshes its volume list and what makes `diskutil`
block for minutes before failing. It continued for **over an hour** across
killing the application, the extension, and `fskit_agent`.

## Expected behaviour

Any one of the following would resolve this:

1. `fskitd`'s auto-eject, on detecting that a volume's provider has
   disconnected, should successfully force-unmount the volume, performing the
   unmount with its own root credentials.

2. Failing that, `unmount(2)` with `MNT_FORCE` from **root** should succeed
   against a provider-less FSKit volume, so that `diskutil` can recover it.

3. LiveFS should bound its lookup retries and begin returning `ESTALE` or
   `ENXIO` rather than retrying indefinitely, so that Finder, `mount` and
   `diskutil` are not blocked machine-wide by a dead volume. This is worth doing
   independently of the other two: it is what turns a broken volume into a
   broken *machine*.

Additionally, it would be reasonable for `FSClient` to expose an unmount or
teardown counterpart, so that a mounting application can clean up a volume it
created. At present `FSClient` exposes only `fetchInstalledExtensions`,
`mountSingleVolume` and `openFileSystemExtensionsSettings`.

## Impact

An application that mounts its own volume with `mountSingleVolume` cannot
recover from its own crash. The user is left with a volume that hangs Finder,
`mount` and `diskutil`, with no in-app remedy — recovery requires a Terminal
command with `sudo`, or a reboot. For a sandboxed application with
non-technical users, this is not a recoverable state.

By contrast, the same module mounted via `/sbin/mount -F -t <fsname>` records
the invoking user's uid in `f_owner` and **unmounts cleanly with `umount`**,
including after the provider dies. The defect is specific to the
`mountSingleVolume` path.

## Workaround

```
sudo umount -f "/Volumes/<name>"
```

Not available to a sandboxed application, and not discoverable by an end user.

## Regression status

**Not applicable / untested.** `FSClient.mountSingleVolume` is available only on
macOS 27, so there is no macOS 26 behaviour to compare against for this mount
path. No regression is claimed.

## Deliberately not asserted

The documented teardown mechanism for these volumes appears to be *revocation*
rather than `unmount(2)`:

* `FSResource.h` — `- (void)revoke;` "Revokes the resource. … This effectively
  disconnects this object from its underlying resource."
* `FSVolume.h` — "On unary file systems … the associated volumes unmount when
  such resources disconnect from the system."
* `FSVolume.h` — "FSKit unmounts any mounted volume with a call to
  `unmount(replyHandler:)` prior to the deactivate callback."

Whether a **clean** `revoke()` — called while the module and its backing process
are still alive and healthy — brings the volume down correctly **has not been
measured**, and this report makes no claim that it is broken. Every attempt to
measure it so far was confounded by an unrelated failure in the test environment
before a clean revocation could be issued.

The failure documented above is specifically about a volume whose provider has
*already* died, where no revocation is possible because the owning `FSResource`
died with the process.

## Diagnostics available on request

A `sysdiagnose` captured while the stale mount is present can be provided.
Please say if it would help and it will be attached.

---

## Update: `revoke()` measured against a healthy volume -- it does not tear down, and the module is never asked

The "Open question" above deliberately declined to claim `FSResource.revoke()`
was broken, because every earlier attempt to measure it was confounded by a
volume that was already wedged or a backing service that had already exited.
That measurement has now been taken cleanly, and repeated.

**Setup.** The `FSResource` handed to `mountSingleVolume` is retained for the
life of the mount and `revoke()` is called on that same instance, while the
module process is alive and answering operations normally.

**Observed, consistently:**

```
21:55:22.764  revoking FSResource for /Volumes/Enter Space (isRevoked=false)
21:55:25.797  revoke() did not remove /Volumes/Enter Space within 3.0s (owner uid=0)
21:55:25.798  unmount(2) failed: errno=1 EPERM   (expected: f_owner=0)
21:55:25.798  could not tear down -- left mounted
```

**And the module is never asked to tear down.** The volume implements
`unmount(replyHandler:)` and `deactivate(options:replyHandler:)`, both of which
log on entry at a level that persists to the unified log. Across four complete
runs:

| log line | occurrences |
|---|---|
| `mount: entered` | 4 (once per run) |
| `unmount: entered` | **0** |
| `deactivate: entered` | **0** |

`mount: entered` is emitted by the same logger, in the same category, at the
same level, in the same runs. So the absence of the other two is evidence, not
a logging artifact: **FSKit does not invoke `unmount` or `deactivate` on the
volume when its resource is revoked.**

The volume therefore stays in the mount table because nothing ever drives its
teardown. Recovery still requires `sudo umount -f`.

**Why this matters for the report as a whole.** `FSClient` exposes no unmount
method, and `FSResource.h` documents `revoke()` as disconnecting the object from
its underlying resource -- so revocation is the only teardown path available to
the process that created the mount. If it does not drive teardown, an
application that mounts a volume has no supported way to unmount it, even while
everything is healthy. That is a stronger and simpler statement than the
stale-mount case above, and it does not depend on anything having gone wrong
first.

**Expected:** `revoke()` should either drive the volume through `unmount` /
`deactivate` and remove it from the mount table, or report that it cannot. At
minimum, the module should be told that teardown is being attempted.

### Follow-on consequence: each failed teardown pollutes fskitd

Because `revoke()` does not remove the volume, every mount ends stranded and
must be cleared with `umount -f`. `fskitd` then retains a dead mount entry for
it and retries connecting to it indefinitely:

```
[com.apple.LiveFS] connect called on dead mount entry
[com.apple.LiveFS] Auto-connect failed with error Code=61, mount id 19
[com.apple.LiveFS] lifs_getattr_send: Unable to get fsobj for idx 19
```

These entries accumulate -- roughly one per mount -- and survive unmounting,
killing the module, and killing the mounting application. One was still being
retried 36 minutes and several mounts later.

They are not inert. With stale entries present, an unrelated later mount of the
same file system behaves differently and can wedge; with the daemon freshly
restarted, the same build on the same machine does not. Only `killall fskitd` or
a reboot clears them.

So a file system that hits the teardown defect does not merely fail to clean up
after itself -- it degrades the daemon for every FSKit mount that follows, and
the degradation is invisible unless someone thinks to look at the `LiveFS` log.
