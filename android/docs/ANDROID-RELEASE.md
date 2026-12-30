# Releasing the Android app

The APK is distributed from GitHub Releases, and the app is also on Google Play (see the last section).

## The signing key (once)

Android only installs an update signed with the same key as the app already
on the phone. **If this key is lost, nobody can update**: they have to
uninstall, which removes their drives and syncs. Keep a copy somewhere safe
that isn't this repository.

1. Create it (you'll be asked for a password; use the same one for the key):

   ```bash
   keytool -genkeypair -v -keystore enter-space-light.jks -alias esl -keyalg RSA -keysize 4096 -validity 12000 -dname "CN=Enter Space Light"
   ```

   The certificate name is public: anyone can read it from the APK. Don't
   put a personal name or address in it.

2. Add two repository secrets (GitHub → Settings → Secrets and variables →
   Actions): `ANDROID_KEYSTORE_BASE64` (`base64 -i enter-space-light.jks`) and
   `ANDROID_KEYSTORE_PASSWORD`.

To sign a build on your own machine instead, create
`android/keystore.properties` (ignored by git) with `storeFile`,
`storePassword`, `keyAlias=esl` and `keyPassword`, then run
`scripts/build-android.sh <version> release`.

## Google's developer verification

Google is introducing identity verification for Android developers, including
apps installed outside Google Play. As of November 2026 it applies to apps from
participating stores in Brazil, Indonesia, Singapore and Thailand, not to APKs
downloaded directly, and Google plans a worldwide expansion in 2027. Check the
[current rules](https://developer.android.com/developer-verification) before
relying on this.

## Checklist

1. `node ../../_shared/soren/soren.mjs run "Enter Space Light"` is green
   (the `android` suite runs the app on an emulator).
2. Date the CHANGELOG section, push, wait for CI, then push the tag: `vX.Y.Z-rc.N` for testers only (a GitHub
   pre-release), `vX.Y.Z` for everyone.

## Google Play

Package `io.github.blaineam.enterspacelight`. The version code is
`major*1000000 + minor*10000 + patch*100 + pre`, where `pre` is 99 for a final version and 49 + N for `-rc.N`
(8.0.1 is 8000199, 8.0.1-rc.2 is 8000151), so a candidate always sorts below its final version.

- **Build:** the manual **Play** workflow (Actions → Play) builds the signed app bundle with
  `scripts/build-android.sh <version> play`. The `play` build is the free-only edition: the
  engine is built with the `play` tag (no purchases, and no word about them; see `docs/FREE-TIER.md`), and
  `android/app/src/play` changes the shell's wording and removes the battery-optimisation permission Play
  restricts. The build stops if `android/tools/play-words.mjs` finds the wrong edition or a word about buying.
- **Store text:** `node android/tools/play-words.mjs` checks `android/play/listings` and the screenshot
  headlines. Take the screenshots from a Play build: a debug build shows screens this edition doesn't have.
- **Signing:** the same `ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` secrets. With Play App
  Signing, this key is the *upload* key; Google holds the key users' phones see.
- **Upload:** `android/tools/play.mjs` uses the service account in the `PLAY_SERVICE_ACCOUNT_JSON`
  secret. It can only create an internal-testing draft; it cannot release to production. Promote to
  closed, open (beta) or production testing in Play Console.
- **Actions:** `check` (read-only), `listings` (`android/play/listings`), `images`
  (`android/play/graphics` and `shots`), `bundle`. Each is a dry run unless **commit** is ticked.
