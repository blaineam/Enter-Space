<p align="center">
  <a href="https://wemiller.com/apps/enter-space/"><img src="docs/readme/icon.png" width="128" height="128" alt="Enter Space's app icon"></a>
</p>

<h1 align="center">Enter Space</h1>

<p align="center"><b>All your cloud storage, one place.</b></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6746350540"><img src="docs/readme/app-store.png" height="44" alt="Get Enter Space on the App Store"></a>&nbsp;
  <a href="https://apps.microsoft.com/detail/9NJ856XVZM4F"><img src="docs/readme/microsoft-store.png" height="44" alt="Get Enter Space from the Microsoft Store"></a>&nbsp;
  <a href="https://github.com/blaineam/Enter-Space/releases/latest"><img src="docs/readme/download.png" height="44" alt="Downloads for Linux and Android"></a>&nbsp;
  <a href="https://wemiller.com/apps/enter-space/"><img src="docs/readme/website.png" height="44" alt="See more on the website"></a>
</p>

<p align="center">
  <img src="docs/readme/hero.webp" width="100%" alt="Four Enter Space screens on an iPhone: a list of storage places, a photo library, the Theater with old films, and Time Portal showing a folder at an earlier date">
</p>

Some of your files are in Google Drive. Some are in Dropbox, because of that one job. The good photos are on the box humming in the closet. None of this was ever a plan.

Enter Space puts all of it in the places you already look: Finder, the Files app, File Explorer. It talks straight from your device to your storage, so nothing passes through a server of ours, and there's no telemetry.

## One app, many clouds

- **Your clouds, as drives.** Google Drive, OneDrive, Dropbox, S3, a NAS and [about a hundred others](https://wemiller.com/apps/enter-space/faq/), next to your own folders.
- **Backups that remember.** Copy, sync or back up on a schedule. **Time Portal** shows a folder as it was on an earlier day and brings back the file you deleted.
- **Photos, films and music.** One photo timeline across every cloud. **Theater** puts your films on shelves with artwork, and your music gets a proper library.
- **A lock of your own.** Encrypt files on your device before they're uploaded, so your storage provider only ever holds scrambled ones.
- **A good tidy-up.** **Doppel** finds the copies you forgot about, and Space Inspector shows what's eating the room.

## What it costs

On **iPhone, iPad, Mac and Apple TV**, Enter Space needs a plan: monthly, yearly with a free week to try it, or one payment for good. Every feature is in every plan. [Prices are here](https://wemiller.com/apps/enter-space/pricing/).

On **Windows, Linux and Android**, it's free with one storage account, drives, encryption, restores and a couple of jobs you run by hand. An optional plan adds more accounts, schedules, versioned backups and the libraries.

## Get it

- [iPhone, iPad, Mac, Apple TV and Apple Watch](https://apps.apple.com/app/id6746350540), on version 26 of their systems or later
- [Windows 10 and 11](https://apps.microsoft.com/detail/9NJ856XVZM4F)
- [Linux and Android](https://github.com/blaineam/Enter-Space/releases/latest), Android 8 or later. [Here's how to install them](docs/DESKTOP-AND-ANDROID.md).

## Build it yourself

Windows and Linux share one engine, written in Go (1.27.5 or newer):

```sh
git clone https://github.com/blaineam/Enter-Space.git
cd Enter-Space
go/scripts/build.sh 0.0.0-dev linux/amd64
```

The result lands in `dist/`. Swap in `windows/amd64` or an `arm64` target if you like.

The Apple app is `apple/EnterSpace.xcodeproj`. It needs its storage engine built first, and [this script](apple/ci_scripts/ci_post_clone.sh) shows every step. For the rest of the tour, see [where everything lives](docs/PROJECT-MAP.md) and [the architecture](docs/ARCHITECTURE.md).

## Join the crew

Bugs, ideas and pull requests are all welcome. [Open an issue](https://github.com/blaineam/Enter-Space/issues), or read [how to contribute](CONTRIBUTING.md) first. We keep things friendly here, and the [code of conduct](CODE_OF_CONDUCT.md) says how. For a security problem, please use **Report a vulnerability** on the Security tab.

## Standing on rclone

The heavy lifting is done by [rclone](https://rclone.org), the open-source project that taught computers to speak to every cloud there is. Thank you to everyone who works on it.

## License

Enter Space's code is free software under the [GNU AGPL, version 3](LICENSE). Read it, learn from it, change it and share it, as long as you pass the same freedoms on.

The name, icon and artwork stay with Enter Space, and [TRADEMARKS.md](TRADEMARKS.md) explains what that means for a fork. Parts made by other people keep their own licenses, listed for [Apple devices](apple/THIRD_PARTY_NOTICES.txt) and for [everything else](go/THIRD_PARTY_NOTICES.txt).

<p align="center"><sub>Made by <a href="https://wemiller.com">Blaine Miller</a>, along with <a href="https://wemiller.com/apps/">a whole family of apps</a>.</sub></p>
