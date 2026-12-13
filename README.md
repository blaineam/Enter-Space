<p align="center"><img src="assets/icon-128.png" width="96" alt=""></p>

# Enter Space Light

**Your cloud storage as ordinary drives on Windows, Linux and Android. Free and open source.**

Enter Space Light mounts any [rclone](https://rclone.org) remote (Google Drive, OneDrive, Dropbox, S3, Backblaze B2, SFTP, SMB, WebDAV and about 70 more) as a normal drive. On Windows it is a drive letter (or a folder) in File Explorer, using the cloud files support built into Windows, with nothing extra to install. On Linux it is a folder. Every application, shell and script can use it.

It also runs **backups and syncs**: every few hours, daily at a set time, at sign-in, or **whenever a particular USB drive is plugged in**. Backups keep earlier versions of changed and deleted files, and **Time Portal** lets you browse a backup as it was at any earlier moment and bring files back.

It starts at sign-in, reconnects drives on its own, retries failed uploads and syncs, and tunes rclone for each provider so you don't have to. There is a tray icon and a small settings window. Everything else happens in the file manager you already use.

> Looking for photo, video and music libraries, backups, and the Files app on iPhone, iPad, Mac and Apple TV? That's [Enter Space](https://wemiller.com/apps/enter-space/). Enter Space Light is the light, free sibling for Windows and Linux.

## Install

### Windows 10 and 11 (x64 and Arm)

Download `EnterSpaceLight-<version>-windows-<arch>-setup.exe` from [Releases](https://github.com/blaineam/enter-space-light/releases) and run it. It installs for your user account and needs no administrator rights. Drives need Windows 10 version 1709 or later and an NTFS system disk.

The builds aren't code-signed yet, so SmartScreen may warn on first run: choose **More info → Run anyway**, after checking the download against `SHA256SUMS`.

A portable `.zip` is also available.

#### How Windows drives work

A drive has one of two types, chosen when you add or edit it:

| | **Built into Windows** (default) | **Streaming, with WinFsp** (optional) |
|---|---|---|
| To install | Nothing | The separate [WinFsp](https://winfsp.dev) driver (`winget install WinFsp.WinFsp`, or from the app) |
| How it works | A synced folder, like OneDrive's Files On-Demand, with a drive letter pointing at it | A virtual disk that reads from the server as programs ask |
| Opening a file | Downloads it and keeps it on this PC. A large file may not open until all of it has arrived (see below) | Reads the parts needed, through a size-limited cache |
| Disk space | Downloaded files stay on the PC until you use “Free up space” (see below) | The cache is trimmed automatically |
| Saving | Saved on this PC at once, uploaded a few seconds later | The same, from the cache |

With the built-in type:

- **Files deleted from the server are kept there** for 30 days by default. Deleting moves the server’s copy into a hidden folder, `.enterspace/trash`, which uses space there. Open **Deleted files** on the drive to restore or permanently remove them. Choose 7, 30 or 90 days, until you empty them, or not at all.
  - A file replaced by moving or renaming another over it is kept too. Saving changes into a file keeps no earlier version.
  - **It holds only what had reached the server.** A new file, or changes that haven’t uploaded yet, aren’t in it. Deleting them can be permanent, especially on a drive letter.
  - **Empty** removes everything listed, including what other PCs deleted. Automatically, each PC removes only what it deleted itself, using its own limit and clock. If you reinstall, older deleted files stay until you empty them.
  - Only this app protects the folder. Another tool that syncs or cleans the same storage without excluding `.enterspace/` (including `esl rclone`, run by hand) can destroy it.
  - It needs a server that can move or copy files itself. Where it can’t, the app says so and deleting is permanent.
  - A sync with the `delete_excluded` option would destroy them, so it doesn’t start if its destination already holds some. That is checked before it runs: don’t delete files there on a drive while it is running. The options `include`, `include_from`, `filter_from`, `_config` and `_filter` are refused for every sync: use filter rules instead.
- **“Free up space”, “Always keep on this device” and cloud status icons** are in the drive’s own entry in File Explorer’s sidebar. The drive letter’s view doesn’t show them. They’re offered while the drive keeps deleted files (or is read-only), because without that, “send to Recycle Bin” could permanently destroy a file that was never downloaded.
- **Large files may not start until fully downloaded.** Windows can pass the first bytes to a program while the rest arrives, but Microsoft Defender’s real-time protection, which is on by default, may scan the file first and so wait for all of it. In our Windows 11 test, the first bytes of a 120 MB file limited to 2 MB/s arrived after 59 seconds; with that protection off (GitHub’s test machines, which turn it off), under a second. We haven’t measured the WinFsp type with Defender on.
- A file changed on both sides is **kept twice**: the server's version keeps the name, and this PC's is saved beside it as `name (conflict, PC date).ext`.
- Deleting or renaming needs the server. If it can't be reached, Windows reports an error and nothing changes.
- A delete is refused if the file changed on the server since you last saw it.
- Changes made elsewhere appear within a few minutes (about a minute on providers that announce changes).
- Temporary and unfinished files (`.partial`, `.crdownload`, `desktop.ini`…) aren't uploaded, and a synced file can't be renamed to such a name. A rename to `.tmp` is allowed, because many programs save that way; if no new version takes the old name within 30 seconds, the file gets its old name back.
- A downloaded file's changes can get stuck if it was only partly downloaded and the server's copy then changed. The app shows an error and leaves both alone.
- Renaming or moving things in the drive's folder **while the app isn't running** may be undone when it starts, or leave a second copy.
- **For files already on the server, rely on Deleted files, not Windows’ Recycle Bin.** A drive letter has no Recycle Bin. In the drive’s sidebar entry, or on a drive set up as a folder, recycling a file that was never downloaded reports success but puts nothing in the Recycle Bin. With keeping turned off, deleting on a drive letter is permanent, on the server too.
- Moving a file that was never downloaded **out** of the drive can be refused. If it is, it stays where it was: copy it instead.
- A delete reaches the server a few seconds after the file has gone from the PC. If the server refuses it then, or the app stops first, the file shows up again.
- Online-only documents without a fixed size (such as Google Docs) aren't shown, and of two names differing only in capitals, one is shown.
- Removing a drive, or uninstalling, removes the drive's folder but **keeps any file that was never uploaded**.

The built-in type is new. It is tested end to end on Windows in CI, but not yet widely on real PCs.

### Linux (x86_64 and arm64)

- **Debian, Ubuntu, Mint, Pop!_OS:** `sudo apt install ./enter-space-light_<version>_amd64.deb`
- **Fedora, RHEL, openSUSE:** `sudo dnf install ./enter-space-light-<version>.x86_64.rpm`
- **Anything else:** unpack the `.tar.gz` and run `./install.sh` (installs to `~/.local`, no root). You also need FUSE 3 (`fuse3` on most distros).

Then start **Enter Space Light** from your app menu.

### Android 8.0 and later (arm64)

Download `EnterSpaceLight-<version>-android-arm64.apk` from [Releases](https://github.com/blaineam/enter-space-light/releases) on your phone and open it. It isn't on Google Play: Android asks you to allow installs from your browser or file app. To check that a download is genuine, its signing certificate's SHA-256 is `8E:B7:76:7D:97:DC:A0:FC:98:68:2B:59:30:7C:2F:76:D6:A3:3D:DF:03:F3:5B:B9:83:92:35:31:BB:58:62:E0` (`apksigner verify --print-certs`). Updates are installed the same way; the app doesn't check for them itself.

The Android version is new. It has been tested on an Android 15 emulator, not yet widely on real phones.

Android doesn't let an app mount a filesystem, so drives work differently:

- Each drive appears in the **Files** app and in other apps' open and save screens. Apps that use those get normal file access, including editing in place.
- Apps that only open ordinary file paths, and terminal apps, can't see the drives.
- Allow **Run without battery restrictions** in Settings so scheduled backups run on time. Some phone makers stop background apps regardless.
- Scheduled syncs wait for Wi-Fi unless you allow mobile data.
- **All files access** is only needed to back up or sync files on the phone or a USB drive. Android never lets apps read each other's private data, so that isn't part of a phone backup.

### Uninstall

- **Android:** uninstall it like any app. This removes its drives, syncs and `rclone.conf`; files on your remotes aren't touched.
- **Windows:** Settings → Apps → Installed apps → Enter Space Light → Uninstall. The portable zip: run `esl autostart off` and `esl quit`, then delete the folder. If you installed WinFsp, it is listed separately and can be removed the same way.
- **Linux:** run `esl autostart off` and `esl quit`, then `sudo apt remove enter-space-light` or `sudo dnf remove enter-space-light`. For the tarball, delete `~/.local/bin/esl` and the `enter-space-light` desktop entry and icons under `~/.local/share`.
- Your settings and `rclone.conf` are left in place; delete them by hand if you don't want them.

## Code signing policy

Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org). We're applying now: releases so far are **not signed**. See the full [code signing policy](docs/CODE-SIGNING.md) (team roles, what gets signed) and the [privacy policy](PRIVACY.md).

## First run

1. **Add a remote.** This is the cloud account or server. Providers that sign in through a browser (Google Drive, OneDrive, Dropbox…) open one. Already use rclone? Your existing `rclone.conf` is picked up automatically: it's the same file.
2. **Add a drive** for that remote. It connects immediately and again every time you sign in.
3. Optionally **add a sync**: for example, copy `Pictures` to B2 every night, or mirror a cloud folder to a USB stick whenever it's plugged in.

Start-at-sign-in is turned on the first time you run it. You can turn it off in Settings.

## Backups and Time Portal

**Set up a backup** walks you through five steps:

1. **What:** your whole user folder (recommended), chosen folders, or a whole drive.
2. **Where:** a cloud remote (encrypted ones are listed first), a USB drive, or a folder or network share.
3. **What to skip:** temporary files and caches, browser caches, system files, folders that OneDrive, Dropbox or iCloud already keep online, and optionally developer and game folders.
4. **When and for how long:** the schedule (daily, several times a day, or when the drive is plugged in) and how long to keep old versions.
5. **Review.** It can then set up a second copy somewhere else (one at home, one in the cloud).

How it protects you:

- **Old versions are kept.** A file that is changed or deleted is moved into a dated folder under `.previous-versions` next to the backup, instead of being lost.
- **Retention never removes the last copy.** Expired versions are cleaned up, but never the only remaining copy of a deleted file.
- **A delete guard.** If the source is suddenly empty, or a run would delete more than a quarter of the backup (an unplugged drive, a moved folder), the run stops before deleting anything and tells you.
- **A health check.** You're warned when a backup has never finished, keeps failing, has missed its schedule, or has copied nothing for weeks.

**Time Portal** shows a backup as it was at any earlier backup. Each item is marked **Deleted since**, **Changed since** or **Unchanged**. Select files or folders and put them back where they were (a newer copy is kept beside the restored one), or restore them into a separate folder.

**Works with Enter Space on Apple devices.** Every run writes a small record to the backup (`.enterspace/manifests`) in the same format Enter Space uses on Mac, iPhone and iPad. A backup made by a Mac can be browsed and restored here (**Open another backup…**). The format is shared, so the Apple apps can read these records too, though opening a Windows or Linux backup there needs a matching option in those apps.

## What "tuned automatically" means

You never have to know these flags exist. Anything you set in a drive's or sync's *Advanced* box wins.

- **Full VFS caching** (`--vfs-cache-mode full`), so every program gets normal file behaviour: random writes, seeking, renaming over files, memory-mapped reads. The cache size comes from your free disk space (a fifth of it, split across drives, between 1 GB and 50 GB) and never fills the disk.
- **Write-back of 5 seconds, never 0.** A write-back of 0 makes rclone upload inside `close()` with no queue and no retry. At 5 seconds a failed upload is retried in the background.
- **Per-provider limits.** Google Drive, OneDrive, Dropbox and similar get request-rate limits so they don't throttle you. Object stores (S3, B2, GCS, Azure) get more parallel transfers and fast listing. Mega gets gentle settings. Encrypted (`crypt`) and `alias` remotes are tuned for the storage underneath them.
- **Directory caching that matches the provider.** It is long where the provider reports changes, short where files change behind rclone's back (SFTP, SMB, S3).
- **Windows drives are network drives.** Explorer doesn't write thumbnail caches into them, reports free space correctly and has no recycle bin there.
- **Retries everywhere.** Connection-level retries, then rclone's own retries, then Enter Space Light retries failed syncs after 1, 5 and 15 minutes. Configuration mistakes (a remote that no longer exists) are reported instead of retried.

## Reliability

- A watchdog checks each drive every 30 seconds with a timeout, so a dead server can never hang it. After two failures in a row the drive is remounted, with backoff (5 s → 5 min).
- After the computer wakes from sleep, every drive is checked straight away.
- On Linux, a mount left behind by a crash ("Transport endpoint is not connected") is cleaned up automatically.
- Missed schedules catch up: a nightly sync the laptop slept through runs once on wake, not seven times.
- Only one copy runs per user. Launching it again just opens the window.

## Command line

`esl` controls the running app and is handy in scripts:

```
esl                      open the window (starting the app if needed)
esl status               drives and syncs at a glance
esl connect "Google Drive"      esl disconnect "Google Drive"
esl sync "Pictures backup"      esl stop "Pictures backup"
esl autostart on|off [--headless]
esl quit
esl rclone <anything>    full rclone, same rclone.conf (e.g. esl rclone config)
```

`esl run --no-tray` runs without a tray icon, for servers. `esl autostart on --headless` installs it as a systemd user service.

## Your rclone.conf

Enter Space Light uses rclone's standard `rclone.conf`, so it works side by side with the `rclone` command:

- Edit it in the window (**Remotes → Edit rclone.conf**). A backup is kept, and changes rclone can't read are refused.
- Or run `esl rclone config` for rclone's full interactive editor.
- Encrypted configs are supported. You're asked for the password when the app starts, and you can save it in Windows Credential Manager or your Linux keyring so it unlocks by itself at sign-in.

App settings (drives, syncs, preferences) live separately in `settings.json`: `%APPDATA%\EnterSpaceLight` on Windows, `~/.config/enter-space-light` on Linux.

## Privacy and security

- No accounts, no telemetry, no servers of ours. It connects to the storage you configure (and to each provider's own sign-in page when you sign in). If you ask it to install WinFsp on Windows, `winget` downloads it. See [PRIVACY.md](PRIVACY.md).
- The settings window is served on `127.0.0.1` only and is protected by:
  - a random token that changes every run;
  - a one-time sign-in link;
  - an `HttpOnly`, `SameSite=Strict` session cookie;
  - host checks that block DNS rebinding;
  - a cross-site request guard;
  - a strict Content-Security-Policy.

  Other users on the same machine can't use it.
- See [SECURITY.md](SECURITY.md) to report a vulnerability.

## Building

Go 1.27 or newer, no C compiler:

```bash
./scripts/build.sh 0.1.0                 # all targets into dist/
go test -race ./...                      # unit tests
go test -tags e2e -run TestE2E ./internal/daemon   # end-to-end in a sandbox
```

Windows builds need `-tags cmount`; `build.sh` handles it.

The QA gate is `soren.config.mjs`: unit, end-to-end, cross-target vet, Apple manifest compatibility, the UI script, and `real-mounts`, which requires the GitHub Actions run for the same commit, where Windows (the built-in drive without WinFsp, then WinFsp) and Linux (FUSE) mount real drives, to be green. `ESL_HOME=/some/dir` sandboxes everything (settings, cache, `rclone.conf`, mount folders) for development. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## License

GPL-3.0. See [LICENSE](LICENSE), [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt) (regenerate with `scripts/gen-notices.py`; the app shows it under Settings > About > Open source licenses). "Enter Space" and its icon are trademarks; forks must use their own name and icon ([TRADEMARKS.md](TRADEMARKS.md)). Contributions are welcome under the [contributor agreement](CONTRIBUTING.md).

The optional WinFsp drive type uses WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos — <https://github.com/winfsp/winfsp>. WinFsp isn't included with Enter Space Light.
