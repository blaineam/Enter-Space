# Apple Feedback — FSKit: `FSClient.mountSingleVolume` has no counterpart; an app cannot unmount the volume it mounted

> **NOT PART OF THE REPORT.** File this fourth. Everything below the horizontal
> rule is the report body and can be pasted into Feedback Assistant as-is.
>
> Suggested Feedback Assistant classification:
> **Area:** Core OS → File Systems (FSKit)
> **Type:** Serious Bug — "Incorrect/Unexpected Behavior"
>
> Subject line to paste:
> `FSKit: FSClient.mountSingleVolume has no unmount counterpart — the mounting app cannot unmount its own volume, and only sudo umount -f recovers it`
>
> **Framing matters here.** An earlier draft claimed `FSResource.revoke()` was
> broken. It is not documented to unmount anything — "strips away any underlying
> privileges … disconnects this object from its underlying resource" — so that
> claim invited the answer "you are using the wrong API". The accurate report is
> that there IS no right API. `revoke()` appears only as the closest candidate,
> and its behaviour is reported as evidence, not as the defect.
>
> **This is the report report 3 deliberately did not make.** Report 3
> (`APPLE-FEEDBACK-FSKIT-UNMOUNT.md`) is about a volume whose module has already
> DIED, and it explicitly avoided claiming `revoke()` was broken because clean
> teardown had never been successfully measured — every earlier attempt was
> confounded by a wedged volume, a dead module, or a short timeout. It has now
> been measured cleanly. See "How the earlier confounds were eliminated".
>
> Sample project: `docs/apple-feedback/FSKitRenameHangRepro/` (Host target,
> **REVOKE (timed)** button). Requires FSKIT_MOUNTER on the Host App ID and
> FSKIT_MODULE on the MemoryFS App ID.

---

## Summary

`FSClient.mountSingleVolume(resource:bundleID:options:completionHandler:)`
(macOS 27) lets an entitled application mount a single-volume file system. It
performs "the complete workflow of resource loading, volume activation, mount
point creation, and actual mounting".

**There is no corresponding API to undo it.** The complete `FSClient` surface is
`fetchInstalledExtensions`, `mountSingleVolume`, and
`openFileSystemExtensionsSettings`. No unmount, eject, or teardown method exists
on `FSClient`, on `FSResource`, or anywhere else in FSKit that a client can
call.

`FSVolume.Handler.unmount(replyHandler:)` does not fill the gap: it is a
delegate method the *module* implements so the system can tell it to flush
state. It is a notification of an unmount, not a way to request one.

The two candidates an application is left with both fail:

1. **`FSResource.revoke()`** — the closest thing available. Its documentation
   ("strips away any underlying privileges … disconnects this object from its
   underlying resource") does not promise an unmount, and empirically it does
   not produce one: the volume remains in the mount table indefinitely, with
   the module alive and the file system healthy. No error is returned and
   `isRevoked` becomes `true`.
2. **`unmount(2)`** — returns EPERM, correctly: `fskitd` performs the mount as
   root, so `f_owner` is 0 and `safedounmount()` permits unmount only by root
   or the owning uid. The mounting application is never that uid.

Combined with the behaviour in the companion report — `unmount(2)` is EPERM for
the mounting app because `fskitd` mounts as root (`f_owner = 0`), and `fskitd`
itself cannot force-unmount it either — this means **a sandboxed application
has no way to unmount a volume it mounted.** Every quit strands a root-owned
volume. The only recovery is `sudo umount -f`, which an App Store application
cannot perform and cannot ask a user to perform.

## Steps to reproduce

Using the attached sample project (in-memory file system, no network, no disk,
no credentials):

1. Build and run the **Host** target.
2. If prompted, enable the module under
   System Settings → General → Login Items & Extensions → File System Extensions.
3. Press **Mount (control)**. A healthy volume appears at `/Volumes/MemoryFS`.
4. Confirm it is healthy: `ls /Volumes/MemoryFS` returns promptly.
5. Press **REVOKE (timed)**.

The host calls `revoke()` on the retained `FSResource` and then polls the mount
table with `getfsstat(MNT_NOWAIT)` for up to 120 seconds. **The application
remains running for the entire wait.**

## Expected

Either an explicit counterpart to `mountSingleVolume` — e.g.
`FSClient.unmountSingleVolume(...)` — or, if `revoke()` is intended to serve
that purpose, for it to actually unmount the volume and for that to be
documented.

## Actual

The volume is still in the mount table when the poll expires. The host reports:

```
FAIL — volume STILL MOUNTED 120s after revoke() (isRevoked=true).
Recover with: sudo umount -f "/Volumes/MemoryFS"
```

`sudo umount -f` succeeds, confirming the mount is otherwise ordinary.

## How the earlier confounds were eliminated

Every previous attempt to measure this was ambiguous. Each cause has been ruled
out independently:

| Possible confound | Ruled out by |
|---|---|
| Volume was already wedged | The volume served directory listings milliseconds before the call |
| Module process had died | The module process is alive throughout and after |
| `revoke()` is async and was cut short | The waiting process stays alive; measured at 3s, ~30s and 120s — all identical |
| The app exited before FSKit finished | The app does not exit; the poll runs on the main app while it stays open |
| A resource that was never valid | `isRevoked` is `false` before the call and `true` after |

The 3-second and 30-second results are indistinguishable from the 120-second
one. **Waiting longer is not the missing ingredient.**

## Impact

A file system extension distributed on the App Store cannot clean up after
itself, and no combination of shipping APIs lets it. On every quit — normal quit, force quit, crash — the volume it mounted
is left behind, owned by root, and the user must run `sudo umount -f` in
Terminal to recover. This is not a state a shipping application can leave a
user in, and it is the single largest obstacle to shipping an app-direct FSKit
file system.

## Environment

- macOS 27 beta (build as noted in the attached sysdiagnose)
- Apple silicon
- Volume mounted via `FSClient.mountSingleVolume`, module is an in-process
  `FSUnaryFileSystem` with an in-memory backing store

## Deliberately not asserted

- **No claim that `unmount(2)` returning EPERM is wrong.** That is correct
  behaviour: `safedounmount()` permits unmount only by root or the owning uid,
  and `fskitd` mounted as root. It is reported only as the reason no fallback
  exists.
- **No claim that `revoke()` is documented to unmount.** It is not, and this
  report does not assert otherwise. Its behaviour is included because it is the
  only candidate an application has, so its outcome bears on whether the gap is
  real.
- **No claim about `revoke()` on a volume whose module has already exited.**
  That case is the companion report. This report is exclusively about a healthy,
  live volume.
- **No claim that a completion handler or error was expected.** The API returns
  no error, and the report does not depend on whether one should exist — only on
  the mount surviving.
