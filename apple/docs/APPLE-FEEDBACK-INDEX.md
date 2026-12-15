# Apple Feedback — FSKit defects, filing package

Three separate defects, three separate Feedback Assistant reports. **File them
individually.** Apple triages per-issue; bundling them weakens all three.

Each file below contains a short header block marked *NOT PART OF THE REPORT*
with the suggested area, type and subject line, then a horizontal rule, then the
report body. Everything below the rule pastes directly into the Description
field — no repo references, no internal terminology.

## Filing order

### 1. Reply-rejection wedge — file first

**File:** `APPLE-FEEDBACK-FSKIT-REPLY-REJECTION.md`

**Title:** FSKit: after `renameItem` replies successfully, no further operations
are issued and the originating syscall never returns; `getmntinfo(3)` then
blocks system-wide

A plain `rename(2)` onto an existing destination. The module answers every
operation sub-millisecond and correctly, then FSKit simply stops calling it. The
`rename(2)` never returns, and because `getmntinfo(3)` then blocks, `mount`,
`diskutil` and Finder hang for every process on the machine. No error, no
diagnostic, no in-module mitigation possible — the module has already replied,
so a module-side watchdog has nothing to fire on.

**Severity: highest.** Machine-wide hang, root required to recover, and the
evidence is the crispest of the three — timestamped per-operation timings
showing the module healthy right up to the silence.

**Why first:** most severe, best-evidenced, and it is the one Apple can act on
without needing to accept any inference about credentials or API design.

**Framing note:** this report is written against a beta and deliberately does
*not* assert a permanent platform limitation. It is exactly the class of defect
that gets fixed between seeds, and the report asks for a fix rather than
documenting a constraint.

### 2. `renamex_np` flags never reach the module

**File:** `APPLE-FEEDBACK-FSKIT-RENAMEX.md`

**Title:** FSKit: `renamex_np(2)` flags never reach `FSVolume.Operations` —
`RENAME_EXCL` silently overwrites the destination it exists to protect and
returns success

`renameItem` is the only rename entry point in FSKit and carries no flags
parameter; nothing matching `renamex`, `RENAME_`, `exchangedata` or `swapItem`
exists anywhere in the SDK's FSKit headers. The kernel downgrades the flag
before it arrives. `RENAME_SWAP` performs a destructive move and reports
success; `RENAME_EXCL` overwrites a destination it was explicitly told not to
touch and reports success. A plain `rename(2)` over an existing file is
indistinguishable from `RENAME_EXCL` at the module boundary, so there is no
conservative in-module fallback either.

**Severity: high — silent data loss.** `RENAME_EXCL` is the worse of the two:
`RENAME_SWAP` merely fails to act, whereas `RENAME_EXCL` destroys exactly the
data the flag exists to protect while telling the caller it succeeded.

### 3. Stale-mount unrecoverability

**File:** `APPLE-FEEDBACK-FSKIT-UNMOUNT.md`

**Title:** FSKit: a volume mounted via `FSClient.mountSingleVolume` cannot be
unmounted once its module exits — `fskitd`'s own force-unmount returns EPERM and
LiveFS retries lookups indefinitely, hanging Finder machine-wide

When the module's process dies, `umount`, `umount -f` and `diskutil unmount
force` all return EPERM, and `fskitd` — as root, with `MNT_FORCE` — cannot eject
its own mount. EPERM for the uid-501 app is *correct* (`f_owner = 0`, and
`safedounmount()` allows only root or the owner); the defect is that fskitd's
auto-eject appears to run in the client's credential context and so can never
eject a mount it made. The unbounded LiveFS `retrying lookup` loop is what
wedges `getmntinfo(3)`.

**Severity: high.** Unrecoverable without root, but a step behind the other two
— part of the behaviour is correct-by-design and the credential-context cause is
an inference from the log rather than a direct measurement.

## Diagnostic attachments

**What helps most, in order:**

1. **A `sysdiagnose` captured while the machine is still in the failed state** —
   for reports 1 and 3, this is the single most useful attachment. It carries
   the `fskitd` and LiveFS logs, the kernel state and the mount table together,
   which is what an Apple engineer needs to see the stall from their side.

   **Timing matters: capture it immediately after reproducing, before doing
   anything to recover.** Once the mount is force-unmounted or the machine is
   rebooted, the state is gone and the sysdiagnose is worth far less.

   Note that the machine is partly hung in this state — `sysdiagnose` itself may
   take a long time or stall on the mount enumeration. Let it run.

   *A sysdiagnose has not been captured. It is a heavy operation and it is your
   call whether to run one — the reports are filable without it, and each ends
   with an offer to provide one on request.*

2. **The per-operation timing log** for report 1. The decisive excerpt is
   already inline in the report. If a fuller log is available from a
   reproduction run, attach it — the value is in showing that every operation
   before the silence replied promptly.

3. **Nothing is needed for report 2.** It reproduces from a ~20-line test
   program against any FSKit module and the steps are self-contained.

## Accuracy notes — keep these

These reports were deliberately written not to overstate. One unsupported claim
gets the whole thing closed as "works as intended".

* **Clean teardown via `FSResource.revoke()` is unmeasured**, not broken.
  Attempts to measure it were confounded repeatedly by unrelated failures. The
  unmount report says so explicitly and makes no claim about it. Do not add one
  without a clean measurement.
* **Regression status is "untested" for all three.** Reports 1 and 3 use
  `FSClient.mountSingleVolume`, which is macOS 27-only, so there is no macOS 26
  behaviour to compare against. Report 2's API-level cause is present in the
  macOS 26.5 SDK headers too, but its runtime behaviour was only measured on
  macOS 27. No regression is claimed anywhere.
* **The cause of the wedge in report 1 is not asserted.** The report describes
  what was observed — replies sent, dispatch stopped — and does not speculate
  about the mechanism inside FSKit.
* **In report 3, EPERM for the app is correctly identified as correct
  behaviour.** The defect claimed is narrower and stronger: fskitd cannot eject
  its own mount, and LiveFS retries without bound.

## Status

**All three submitted** (as of 2026-07-21).

| # | Report | Status |
|---|--------|--------|
| 1 | Reply-rejection / rename hang (`APPLE-FEEDBACK-FSKIT-REPLY-REJECTION.md`) | Submitted. Apple rejected first sysdiagnose (rename returned in 116ms). Follow-up package: **incomplete-getattr hang mode** in `docs/apple-feedback/FSKitRenameHangRepro/` (Desktop zip `FSKitHangRepro-for-Apple.zip`). Capture with `Tools/capture_getattr_hang.sh` only while trigger is BLOCKED. Reply draft: `REPLY-TO-APPLE-RENAME-HANG-FOLLOWUP.txt` |
| 2 | `renamex_np` flags (`APPLE-FEEDBACK-FSKIT-RENAMEX.md`) | Submitted |
| 3 | Stale-mount unmount (`APPLE-FEEDBACK-FSKIT-UNMOUNT.md`) | Submitted — do **not** claim `revoke()` broken *in that report*; report 4 makes the claim on its own evidence |
| 4 | `revoke()` does not unmount (`APPLE-FEEDBACK-FSKIT-REVOKE.md`) | **Drafted 2026-07-31, not yet submitted.** Blocked only on FSKIT_MOUNTER / FSKIT_MODULE being ticked on the sample's `com.example.*` App IDs so the repro can be built and a live run captured |

**`revoke()` is now cleanly measured, so the bar this file set is met.**
Measured 2026-07-31 on a HEALTHY volume — module alive, directory listings
served milliseconds earlier, orderly quit, `revoke()` called on a valid
`FSResource` (`isRevoked` false → true), the calling process kept alive
throughout, and the wait extended from 3s to ~30s. The volume never left the
mount table at any budget; the only effect of waiting longer was a 30s hang.
That eliminates every confound this file was worried about — wedged volume,
dead module, starved async path, process exiting early. The earlier suspicion
that 3s was simply too short is **disproved**.

Optional later: utimes silent discard (suite-only, lower severity).
