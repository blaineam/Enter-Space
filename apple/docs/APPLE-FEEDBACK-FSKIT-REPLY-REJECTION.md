# Apple Feedback — FSKit: an operation stops being completed after the module replies

> **NOT PART OF THE REPORT.** File this first — it is the most severe and the
> best-evidenced of the three. Everything below the horizontal rule is the
> report body and can be pasted into Feedback Assistant as-is.
>
> Suggested Feedback Assistant classification:
> **Area:** Core OS → File Systems (FSKit)
> **Type:** Serious Bug — "Application crash / hang" (this hangs processes
> system-wide and is not recoverable without root)
>
> Subject line to paste:
> `FSKit: after renameItem replies successfully, no further operations are issued and the originating syscall never returns; getmntinfo(3) then blocks system-wide`
>
> **This is filed against a beta.** The report is deliberately written to be
> actionable now rather than to assert a permanent platform limitation — this is
> exactly the class of defect that gets fixed between seeds.

---

## Summary

A `rename(2)` onto an **existing** destination causes a third-party FSKit volume
to stop responding permanently.

The module is instrumented to log every operation on entry and exit with elapsed
time. The trace shows it handling the rename and everything around it in under a
millisecond, and then receiving no further operations at all:

```
18:53:55.858   rename request to backing store   0.000860s
18:53:55.865   volume operation closeItem        0.000835s
18:53:55.938   volume operation lookupItem       0.000272s
               <- no further operations issued to the module for 68 seconds
```

The module's `renameItem` reply handler was invoked, promptly, with a non-error
result. From that moment FSKit asked the module for nothing more. The originating
`rename(2)` never returned — the test driver abandoned it after 25 seconds — and
every subsequent filesystem operation on the volume, from any process, also hung.

The module process remained alive throughout: not crashed, not deadlocked, with
no operation outstanding and nothing logged as an error.

**If the reply was rejected as malformed, nothing said so.** No error was
returned to the module, no diagnostic was logged, and a module has no API by
which to learn that a reply it has already made was not accepted. That is the
core of this report: whatever the underlying cause, the failure is undiagnosable
from the module side and unrecoverable from the user side.

The consequence also extends well past the process that touched the volume. Once
the volume is in this state `getmntinfo(3)` blocks, so **`mount(8)`, `diskutil`
and Finder hang for every process on the machine** — whether or not that process
has gone anywhere near the affected mount.

## Environment

| | |
|---|---|
| macOS | **27.0 beta, build 26A5378n** |
| Hardware | Mac16,8 — Apple M4 Pro |
| Xcode | 26.6 (17F113) |
| SDK | macOS 26.5 |
| Module | `FSUnaryFileSystem` + `FSVolume` implementing `FSVolume.Operations`, packaged as an `.appex` and enabled in System Settings → General → Login Items & Extensions → File System Extensions |
| Resource | `FSGenericURLResource` |
| Mounted via | `FSClient.mountSingleVolume(resource:bundleID:options:completionHandler:)` |

The volume's data is served by a helper process reached over a local socket. The
first line of the trace above is that helper round trip; the other two are FSKit
operations.

## Steps to reproduce

1. Implement a minimal `FSUnaryFileSystem` FSKit module with an
   `FSVolume.Operations` conformance. An in-memory backing store is sufficient.

2. Instrument every operation entry point so each logs its name and the elapsed
   time between entry and calling its reply handler. This instrumentation is
   what makes the defect visible — without it the failure looks like an ordinary
   hang.

3. Package the module as an `.appex`, enable it under System Settings → General
   → Login Items & Extensions → File System Extensions, and mount it:

   ```swift
   let resource = FSGenericURLResource(url: URL(string: "myfs:volume")!)
   FSClient.shared.mountSingleVolume(
       resource: resource,
       bundleID: "com.example.App.FSKit",
       options: []
   ) { mountURL, error in /* mounts at /Volumes/<name> */ }
   ```

4. On the mounted volume, create `dst.txt` with content and `src.txt` with
   different content.

5. Call `rename("src.txt", "dst.txt")` — a plain rename over an existing file,
   no flags.

6. Observe: the syscall does not return. The module's log shows `renameItem`
   completing quickly, and then no further operations.

7. Any further access to the volume, from any process, hangs. From a **second**
   terminal, run `mount` or `diskutil list`, or open a Finder window — these
   hang too.

## Observed behaviour

* `rename(2)` never returns.
* The module replies to `renameItem` in under a millisecond and is then idle.
* No error is delivered to the module, and no reply handler is left uncalled.
* The volume answers nothing afterwards.
* `getmntinfo(3)` blocks for every process that calls it, so `mount(8)`,
  `diskutil` and Finder hang machine-wide.
* `unmount(2)` returns `EPERM`. `mountSingleVolume` mounts are owned by root
  (`f_owner == 0`) and XNU permits unmount only by root or the owning uid.
* Killing the module process does **not** remove the mount.
* Recovery requires `sudo umount -f`.

## Expected behaviour

Any of these would be a substantial improvement, in decreasing order of value.

1. **Complete the operation, or fail it.** After a module replies, the syscall
   should either succeed or return an error. It should not be possible for a
   reply to leave an operation permanently outstanding.

2. **Report a rejected reply to the module.** If FSKit determines that a reply
   is invalid, surface that — an error to the module, or at minimum a logged
   diagnostic naming the operation and the reason. Today a module cannot
   distinguish "my reply was accepted" from "my reply was discarded", which
   makes this entire class of bug undiagnosable from inside a file system
   implementation.

3. **Bound the wait.** An operation that has not completed after some interval
   should fail rather than hang indefinitely, so that a single stuck request
   cannot escalate into a machine-wide `getmntinfo(3)` wedge. Equivalently: a
   stalled FSKit volume should not be able to block mount-table enumeration for
   unrelated processes. This alone would reduce the defect from a machine-wide
   hang to a per-volume one.

4. **Allow the mounting process to force-unmount a volume it created**, so that
   recovery does not require root. This is covered in detail by a separate
   report on unrecoverable stale mounts.

## Why this cannot be worked around in the module

There is no defence available to an implementer. The module answered correctly
and promptly. There is no timeout it can apply, no retry it can make, and no
reply it can send, because it has already replied.

A watchdog inside the module — which this project built, and which successfully
converts *missing* replies into named errors — cannot cover this case, because
the reply was not missing:

| | missing reply | this case |
|---|---|---|
| Module replies? | no | yes, promptly |
| Module-side watchdog fires? | yes | no — nothing to fire on |
| Module can detect the failure? | yes | **no** |
| Module can mitigate? | yes, reply `ETIMEDOUT` | **no, it already replied** |

## What was ruled out

* **A missing or late reply handler.** Every reply handler was called, and the
  timings above are measured from entry to the reply call.
* **A slow backing store.** The three operations before the silence took
  0.86 ms, 0.84 ms and 0.27 ms. The helper process serving the volume's data was
  idle with no request outstanding when dispatch stopped.
* **The module dying.** The extension process remained running throughout.
* **A teardown in progress.** No `unmount` or `deactivate` callback was received
  by the module.
* **A broadly broken module.** See the note below.

## Regression status

**Untested on macOS 26.** The mount path used here,
`FSClient.mountSingleVolume`, is available only on macOS 27, so this exact
configuration cannot be reproduced on macOS 26 for comparison. Whether the same
stall occurs for a module mounted by other means on macOS 26 has not been
measured, and is not claimed either way.

## Note on evidence quality

Everything else in this file system works. A 52-operation suite covering
metadata, directories, file I/O, extended attributes, Cocoa safe-save semantics
and multi-volume isolation passes 47 of 52 against this same module, including
durable writes verified against the backing store. This is not a module that is
broadly broken; it is one specific interaction that is unrecoverable.

## Diagnostics available on request

A `sysdiagnose` captured while the volume is in this state can be provided.
Please say if it would help and it will be attached.

---

## Update: now deterministic and fully traced

The original report described a single sighting. The failure is now
**reproducible on demand** -- four consecutive runs of an identical build, with
nothing changed between them, wedged at the same operation every time. Earlier
variability was traced to test-harness state (orphaned backend processes) and is
unrelated to the defect.

A complete unified-log capture of the module and its host app is available for
the whole run window, at `--info --debug`, and shows the following. Every module
operation completes in under 2ms; the last one is at `.262`; nothing is asked of
the module afterwards.

```
21:48:01.083  bridge op rename      0.0013s
21:48:01.084  volume op renameItem  0.0018s   <- reply handler invoked, success
21:48:01.086  volume op reclaimItem x2
21:48:01.088  volume op openItem / read / closeItem
21:48:01.247  volume op lookupItem xN  (all <1ms)
21:48:01.262  <- final operation; no further requests issued to the module
```

The module process stays alive and idle. It has no operation outstanding, holds
no lock, and is not deadlocked -- it is simply never asked for anything again.
The originating syscall never returns; the driver abandoned it after 25 seconds.
Every subsequent access to the volume from any process also hangs, and the mount
can then only be removed with `sudo umount -f`.

The module is instrumented to reply on every path, with a watchdog that replies
ETIMEDOUT if any operation fails to answer within its budget. **No watchdog
fired**, which is independent confirmation that no reply was outstanding: the
module had answered everything it was asked.

This strengthens the central request in "Expected behaviour" above. Whatever
causes FSKit to stop after a reply, a file system implementer currently has no
way to observe it: there is no error, no callback, and no log entry indicating
that a reply was not accepted or that an operation was abandoned. A diagnostic
at that point would turn an unrecoverable, undiagnosable hang into an ordinary
bug report.
