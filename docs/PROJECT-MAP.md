# Where everything lives

One repository, six platforms. This is the map, for people who read the code or build it. If you only want to use Enter Space, the [readme](../README.md) is the friendlier place to start.

Enter Space mounts any [rclone](https://rclone.org) remote (Google Drive, OneDrive, Dropbox, S3, Backblaze B2, SFTP, SMB, WebDAV and about 70 more) as a normal drive or folder, runs backups and syncs with versioned history, and on Apple devices adds photo, video and music libraries.

| Folder | What it is |
|---|---|
| [`apple/`](../apple) | iPhone, iPad, Mac, Apple TV and Apple Watch (Xcode project, File Provider and FSKit extensions, Rust core) |
| [`go/`](../go) | The engine shared by Windows, Linux and Android: daemon, mounts, sync and backup jobs, licence checks, web settings UI |
| [`windows/`](../windows) | Installer, Microsoft Store package, Windows QA |
| [`linux/`](../linux) | `.deb`, `.rpm` and tarball packaging |
| [`android/`](../android) | The Android app |
| [`docs/`](.) | Architecture, free tier, packs and licences, security |

Each platform has its own CI workflow that runs only when its folder (or `go/`, for Windows, Linux and Android) changes.

## Free and paid

On Windows, Linux and Android, the free app is a single-remote cloud mount with optional encryption. Everything else (more remotes, backups and syncs, automation, the libraries) is optional paid support that funds new features and fixes for new operating systems and devices. See [docs/FREE-TIER.md](FREE-TIER.md) for exactly what is free on each platform and how the limits work.

## Install

- **iPhone, iPad, Mac, Apple TV, Apple Watch:** the App Store.
- **Windows, Linux, Android:** [docs/DESKTOP-AND-ANDROID.md](DESKTOP-AND-ANDROID.md) has the install steps and the details of each platform.

## Building

```bash
cd go && go test -race ./...           # the shared engine
go/scripts/build.sh 0.0.0-dev linux/amd64   # a platform build, output in dist/
```

The Apple app builds from `apple/EnterSpace.xcodeproj` in Xcode.

## Releases

One version number for every platform. A tag `vMAJOR.MINOR.PATCH` builds every platform's files and attaches them to a single release.

## Contributing, security and license

[CONTRIBUTING.md](../CONTRIBUTING.md), [SECURITY.md](../SECURITY.md), [PRIVACY.md](../PRIVACY.md), [TRADEMARKS.md](../TRADEMARKS.md). AGPL-3.0: see [LICENSE](../LICENSE) and [go/NOTICE](../go/NOTICE). Third-party notices: [go/THIRD_PARTY_NOTICES.txt](../go/THIRD_PARTY_NOTICES.txt) and [apple/THIRD_PARTY_NOTICES.txt](../apple/THIRD_PARTY_NOTICES.txt).
