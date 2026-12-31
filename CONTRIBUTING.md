# Come and help

Thanks for looking under the hood of Enter Space. Bug reports, ideas, translations and code are all welcome, and you don't need to be an expert.

**Found a bug or have an idea?** [Open an issue](https://github.com/blaineam/Enter-Space/issues). Say what you did, what you expected and what happened instead. A log (Settings → Log, or **Open log folder**) is the most useful thing you can add. Look it over first and take out anything private.

**Found a security problem?** Please don't open an issue. Use **Report a vulnerability** on the repository's **Security** tab, so it can be fixed before it's public.

Everyone here follows the [code of conduct](CODE_OF_CONDUCT.md). The short version: be kind.

## Code contributions

Enter Space is AGPL-3.0. The Apple editions ship through the App Store and the others through several stores, so every contribution is also licensed to the maintainer under the [Contributor License Agreement](CLA.md). By opening a pull request you agree to it. If you can't agree to it, please open an issue describing the change instead. The name and icon are not licensed: see [TRADEMARKS.md](TRADEMARKS.md).

Before opening a pull request:

```bash
cd go
gofmt -l .                     # must print nothing
go test -race ./...
go test -tags e2e -run TestE2E ./internal/daemon
```

- The repo is split by platform: `go/` (the engine shared by Windows, Linux and Android), `windows/`, `linux/`, `android/` and `apple/` (iPhone, iPad, Mac, Apple TV and Apple Watch). CI runs only for the area you change, and a change in `go/` runs all three of Windows, Linux and Android.
- What is free and what is paid is described in `docs/FREE-TIER.md`. A change must not move a free feature behind a paywall, and every paid feature stays optional.
- Leave rclone to do the storage work. Add tuning in `internal/tune` (with a test that the option names exist in rclone), not by patching rclone.
- Anything that touches the local API must keep the protections in `internal/daemon/http.go`: the host check, the bearer or session check, `X-ESL` on writes, and CSP.
- Never write outside `ESL_HOME` when it is set. The tests rely on that sandbox.
