# Apple Feedback — FSKit: `renamex_np(2)` flags never reach the module

> **NOT PART OF THE REPORT.** File this second. Everything below the horizontal
> rule is the report body and can be pasted into Feedback Assistant as-is.
>
> Suggested Feedback Assistant classification:
> **Area:** Core OS → File Systems (FSKit)
> **Type:** Serious Bug — data loss. (`RENAME_EXCL` destroys a file it was
> explicitly told not to touch, and reports success. If a "data loss" option is
> not offered for this area, use "Incorrect / Unexpected Behavior" and say
> "silent data loss" in the first line.)
>
> Subject line to paste:
> `FSKit: renamex_np(2) flags never reach FSVolume.Operations — RENAME_EXCL silently overwrites the destination it exists to protect and returns success`

---

## Summary

`FSVolume.Operations` exposes exactly one rename entry point, and it carries no
flags:

```objc
- (void)renameItem:(FSItem *)item
       inDirectory:(FSItem *)sourceDirectory
             named:(FSFileName *)sourceName
                to:(FSFileName *)destinationName
       inDirectory:(FSItem *)destinationDirectory
          overItem:(FSItem * _Nullable)overItem
      replyHandler:...;
```

Searching the entire FSKit header surface in the macOS 26.5 SDK for `renamex`,
`RENAME_`, `exchangedata`, `swapItem` or any equivalent returns nothing. There is
no other rename entry point, and no flags parameter anywhere.

The result is that `renamex_np(2)` flags are discarded somewhere between the
syscall and the file system module. Both flags a caller can pass are affected,
and in both cases the syscall returns success while performing an operation the
caller did not ask for.

Critically, the module **cannot detect either case**. A plain `rename(2)` over an
existing destination and a flagged `renamex_np(2)` arrive at `renameItem`
identically — same selector, same arguments, `overItem` non-nil, nothing to
distinguish them.

### 1. `RENAME_EXCL` overwrites the destination — the one thing it forbids

`renamex_np(src, dst, RENAME_EXCL)` against an **existing** `dst` returns 0 and
replaces `dst`. `RENAME_EXCL` is documented to fail with `EEXIST` if the
destination exists. It is the primitive a caller reaches for *specifically* to
avoid clobbering — to claim a lockfile, or to publish a file exactly once without
a time-of-check-to-time-of-use window.

This is the more serious of the two behaviours. The caller is told the operation
succeeded, and the data the flag existed to protect is gone.

### 2. `RENAME_SWAP` reports success without exchanging

`renamex_np(a, b, RENAME_SWAP)` returns 0. The two files are not exchanged: `a`
has been moved onto `b`, and the original `b` no longer exists.

A caller that asked for an atomic exchange is told it happened. It did not, and
one of the two files has been destroyed. This is the pattern behind
"write to a temporary file, then swap it into place" — under `RENAME_SWAP` on an
FSKit volume the temporary file is consumed rather than exchanged.

## Environment

| | |
|---|---|
| macOS | **27.0 beta, build 26A5378n** |
| Hardware | Mac16,8 — Apple M4 Pro |
| Xcode | 26.6 (17F113) |
| SDK | macOS 26.5 — this is the SDK whose FSKit headers were searched |
| Module | `FSUnaryFileSystem` + `FSVolume` implementing `FSVolume.Operations`, packaged as an `.appex` |
| Resource | `FSGenericURLResource` |
| Mounted via | `FSClient.mountSingleVolume(resource:bundleID:options:completionHandler:)` |

## Steps to reproduce

1. Implement a minimal `FSUnaryFileSystem` FSKit module with an
   `FSVolume.Operations` conformance and mount it. An in-memory backing store is
   sufficient. Log every call to `renameItem`, including whether `overItem` is
   nil.

2. On the mounted volume, create `dst.txt` with known content, and `src.txt`
   with different, distinguishable content.

3. Call `renamex_np("src.txt", "dst.txt", RENAME_EXCL)`.
   * Check the return value.
   * Check the contents of `dst.txt`.

4. Recreate both files, then call `renamex_np("a.txt", "b.txt", RENAME_SWAP)`.
   * Check the return value.
   * Check whether the two files' contents were exchanged, and whether both
     files still exist.

5. In both cases, check the module's log: `renameItem` is invoked with no
   indication that any flag was requested.

These were measured through an automated suite issuing the syscalls directly
against a live mount.

## Observed behaviour

```
renamex_np(RENAME_EXCL)   returned 0 (success); destination was overwritten   (17ms)
renamex_np(RENAME_SWAP)   returned 0 (success); no exchange performed         (39ms)
```

The module's `renameItem` is invoked in both cases with `overItem` non-nil and
no flag information of any kind.

## Expected behaviour

Any of the following would be correct. The current behaviour is not.

1. **Preferred** — extend the rename operation so a module can receive the
   `renamex_np` flags and honour or reject them. A module that cannot implement
   an atomic exchange could then return `ENOTSUP`, which callers already handle.

2. **Acceptable** — have FSKit enforce the flags itself before invoking the
   module. It already performs a destination lookup — that is where `overItem`
   comes from — so `RENAME_EXCL` could be failed with `EEXIST` at that point
   without involving the module at all.

3. **Minimum** — fail `renamex_np(2)` with `ENOTSUP` on FSKit volumes rather
   than silently downgrading it to a plain rename. Refusing an operation that
   cannot be performed correctly is always safe; silently performing a
   *different* operation is not.

The current behaviour is the one option with no safe failure mode: the caller
receives success for an operation that did not happen, and in the `RENAME_EXCL`
case the data it was protecting has been destroyed.

## Impact

`RENAME_EXCL` is a silent data-loss defect that no third-party file system can
defend against, because the information needed to defend against it is discarded
before the module is reached.

A module cannot even fail conservatively. Rejecting every rename onto an
existing destination would honour `RENAME_EXCL` — and would break plain
`rename(2)` over an existing file, which is correct behaviour and must keep
working. The two arrive at the same entry point with identical arguments. There
is no way to tell them apart.

The practical effect is that any application using `RENAME_EXCL` as a
mutual-exclusion or publish-once primitive, or `RENAME_SWAP` as an atomic
publish, is silently unsafe on every FSKit volume — and neither the application
nor the file system implementer has any way to detect it.

## Regression status

**Untested on macOS 26.** The absence of any flags parameter is a property of
the FSKit API surface and is equally true in the macOS 26.5 SDK headers, so the
API-level cause is not new in macOS 27. The *runtime* behaviour above was
measured only on macOS 27.0 beta 26A5378n and has not been compared against
macOS 26. No regression is claimed.

## Note on evidence quality

This was measured during a run in which 47 of 52 volume operations passed with
no hangs and no skipped tests, so it does not rest on a stalled volume or a
broken backend. The renames above ran on a fully healthy mount.
