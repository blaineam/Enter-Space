# Parity: Windows, Linux and Android vs the Apple Enter Space

Goal (owner, 2026-12-18): the Windows, Linux and Android apps reach feature parity with the Apple app wherever the platform has an equivalent. One engine (`go/`) serves all three, so most rows are one change for three platforms. Free tier and paid split: `FREE-TIER.md`. Packs in detail: `PACKS-PARITY.md`. No prices in this repo.

Legend: **Done** built and tested. **Part** some of it. **Gap** not built. **n/a** no equivalent on that platform. Priority: P0 do now, P1 next, P2 later, P3 only if cheap.

| # | Capability (Apple) | Windows / Linux / Android today | Status | Priority |
|---|---|---|---|---|
| 1 | Free tier: ONE storage account, crypt/alias layers free | Rule, pin, 24-hour change limit, enforcement in the daemon (`entitle`, `freetier.go`) | Done | |
| 2 | Free-account picker, "Free account" marker, once-a-day message | API done; **UI** now in Remotes (`freetier.js`) | Done (this change) | P0 |
| 3 | Paid features always labelled paid and optional, with the support note | Packs card and 402 toasts have it; sync dialog "When it runs" now carries a Paid tag | Part | P0 |
| 4 | Up to two saved manual jobs, one run a day | Enforced; the UI shows the 402 reason only | Part (UI hint) | P1 |
| 5 | Licensing through the shared Worker (`enterspace-light`, `ESL1`) | Done: checkout, claim, refresh, installs, Lifetime codes, 7-day grace | Done | |
| 6 | Miller Suite / Ultimate unlock Enter Space | Client accepts any licence carrying `all`; the **catalog entries live in the Licensing service**, not this repo | Gap (Licensing session) | P0 (not here) |
| 7 | Drives as files: File Provider (iOS/Mac) | Windows Cloud Files, Linux FUSE, Android DocumentsProvider | Done | |
| 8 | FSKit Finder volume (macOS only) | n/a | n/a | |
| 9 | Copy / sync / move / bisync jobs, schedules, run-at-start, on-volume | Done (all gated as paid automation except manual) | Done | |
| 10 | Versioned backups, backup wizard, Time Portal browse and restore | Done (wizard, portal, restore) | Done | |
| 11 | Theater, Music, Photos (library apps), Doppel, Space Inspector | Packs, per `PACKS-PARITY.md` (Photos ~45%, Music ~65%) | Part | P1: Photos restore/offline, Music tag editing |
| 12 | Offline "keep downloaded" | Cloud Files pin / Android DocumentsProvider cache; no explicit UI | Gap | P1 |
| 13 | Public links (share a file) | `POST /api/link` (rclone public link, free-account rule applies) and a Get link button per remote | Done (this change); the UI wants a Hank/CI click-through | P1 |
| 14 | Serve (local web/WebDAV/S3 server) | `esl rclone serve` works; no UI | Gap | P2 |
| 15 | Bulk rename, file locking, file versioning actions | Not exposed (a file manager owns these on desktop) | n/a / P3 | P3 |
| 16 | Code editor + Git, SSH key manager, Git mirror | Desktop has real editors and git | n/a | |
| 17 | Photos auto-backup (new photos) | Android: a job over DCIM covers it; desktop n/a | Part (Android) | P1: one-tap "back up my photos" on Android |
| 18 | Watched folders (change triggers) | Interval, daily, start, on-volume only | Gap | P1 (Linux inotify, Windows ReadDirectoryChanges) |
| 19 | Apple Watch, CarPlay, widgets, tvOS | n/a (Wear OS / Android Auto / widgets are separate products) | n/a | P3 |
| 20 | Share extension (send files in) | Android share target | Gap | P2 |
| 21 | Nine languages in the app | Store listings in nine; the settings UI is English only | Gap | P1 |
| 22 | Comic (CBZ) reading, media gallery of the free remote | Photos/Theater packs cover media; no comics | Gap | P3 |
| 23 | Secure Drop, encrypted cache | Not built; crypt remotes cover encryption | Gap | P3 |
| 24 | Settings parity (bandwidth, cache, log level, autostart) | Done | Done | |

## Order of work

1. P0 rows 2 and 3: free-account picker and paid labels in the web UI (this change). Row 6 is the Licensing session's: ask for `enterspace-light` under Suite and Ultimate.
2. P1 row 21 (localised settings UI), 18 (watched folders), 12 and 13 (offline pins, public links), 17 (Android photo backup shortcut).
3. P2 and P3 only on the owner's word.

Every change ships with a Go or node test, a CHANGELOG line, and UI work is checked in the Hank guest or CI, never on the owner's Mac.
