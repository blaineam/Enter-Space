# Ari ↔ Enter Space Inline Assist QA (`ari-assist`)

The code editor's **Inline Assist (⌘I)** does not run a model itself. On macOS,
`EditorAssistService` (EnterSpace/Models/EditorAssistService.swift) sends the
selection and the instruction to **Ari's Local Inference API** on
`127.0.0.1:8765` (`POST /v1/chat/completions`, OpenAI shape, bearer token), Ari
routes the prompt to whichever model it is configured for, and Keystone shows the
reply as a proposal (Accept ⌘⏎ / Reject / Try Again) over the selection.

The Soren suite `ari-assist` proves that whole loop automatically, with a real
Ari, inside the macOS QA VM — never on the owner's Mac.

## Run it

```sh
cd "<Enter Space checkout>"
ENTER_SPACE_ROOT="$PWD" node ~/Documents/mine/Personal/Apps/_shared/soren/soren.mjs run "$PWD/Scripts/soren/soren.config.mjs" ari-assist
```

(`soren run "Enter Space" ari-assist` works once the Apps-level
`soren.config.mjs` carries the suite; passing the config path works from any
worktree.) To iterate on the guest side without rebuilding either app:

```sh
ENTER_SPACE_ROOT="$PWD" ES_ARI_QA_REUSE_BUILDS=1 node Scripts/soren/ari-assist/run.mjs
```

Prerequisites are the ones every `vm: true` suite has (the UTM "Soren" guest
up, `~/.ssh/soren_vm_ed25519`, `~/qa/bin/node` in the guest) plus the Ari
checkout at `~/Documents/mine/Personal/Apps/Ari/Ari` (`ARI_ROOT` overrides).
Missing any of those, the suite prints `soren-skip:` and Soren reports SKIP,
never PASS. The run holds the shared `$TMPDIR/soren-vm.lock`, so it queues
behind other VM suites and nothing else should drive the guest meanwhile.

## What runs

`Scripts/soren/ari-assist/run.mjs` (reuses `_shared/soren/lib/vm.mjs` for ssh,
rsync, the lock and `test-without-building`):

| step | where | what |
|---|---|---|
| 1 | host | `xcodebuild build` Ari (`Ari.xcodeproj`, scheme `Ari`, macOS, Debug). Ad hoc, `CODE_SIGN_ENTITLEMENTS=` empty, `ENABLE_APP_SANDBOX=NO`: the guest has no provisioning profile and AMFI would kill a build carrying iCloud / keychain-group / Siri entitlements. |
| 2 | host | `xcodebuild build-for-testing` Enter Space with the `ui-macos` settings: the isolated `com.blainemiller.ReSpace.uitest` identity (the Mac UI suite refuses any other), ad hoc. |
| 3 | host | take the VM lock; rsync `Ari.app` to `~/qa/ari-assist/`, the stub next to it, the test products to the same absolute path as on the host. |
| 4 | guest | start `stub-openai-server.mjs` on `127.0.0.1:18765` with the guest's node. |
| 5 | guest | launch Ari in the desktop session (`sudo launchctl asuser … sudo -u soren`) with `ARI_LOCAL_API_TOKEN=<random per run>` and launch arguments `-LocalAPI_Enabled YES -LocalAPI_Port 8765 -OpenAICompatible_Endpoints '<data>…</data>' -SelectedOpenAICompatibleModel esqa::upper -UseSelectedModel YES -SelectedCloudProvider OpenAI-Compatible`; wait for `GET /v1/health` = 200 with the token; check `GET /v1/models` lists `OpenAI-Compatible::esqa::upper`; one `curl` chat completion must come back uppercased. |
| 6 | guest | `xcodebuild test-without-building` with `TEST_RUNNER_ES_ARI_QA_ENDPOINT / _TOKEN / _MODEL`, `-only-testing` the two classes below. The Soren dialog watcher (vmprep) presses Allow on any system prompt. |
| 7 | guest → host | quit Ari and the stub, print their logs, pull `result.xcresult` to `/tmp/soren-dd-enter-space-ari-assist*/soren-ari-assist-<stamp>.xcresult`. |

### The stub model

`Scripts/soren/ari-assist/stub-openai-server.mjs` — Node, zero dependencies.
Ari's **"OpenAI-compatible server"** provider is pointed at it. It finds the
selection Enter Space put in the prompt (`Selection to rewrite:\n<<<\n…\n>>>`,
see `EditorAssistService.prompt`) and answers with that text **uppercased**;
an instruction containing `fenced` wraps the answer in ```` ```swift ```` fences
so `cleanReply` is exercised too. It speaks SSE when Ari asks for `stream: true`
(Ari's custom-endpoint client always does) and plain JSON otherwise, and serves
`/v1/models`. Nothing leaves the guest; no provider key, no Apple Intelligence
(which does not work in the VM), no model download.

### The tests

Both skip (`XCTSkip`) unless `ES_ARI_QA_ENDPOINT` and `ES_ARI_QA_TOKEN` are in
the test process's environment, so `macos-unit`, `ios-unit` and `ui-macos`
never need an Ari. The suite fails a run where they skipped.

**`EnterSpaceTests/EditorAssistAriRoundTripTests`** (service level, in the
unit-test host):
- `ariHealth` is true and `ariModels` lists the QA model;
- `rewrite("let used: Int64", "shout it")` returns exactly `LET USED: INT64`;
- a `fenced` instruction comes back with the fences stripped and the
  no-trailing-newline convention kept;
- a wrong bearer token surfaces as `EditorAssistError.ariUnavailable("HTTP 401 …")`.

The token goes through `EditorAssistSettings.setAriToken`, which under XCTest
lands in `ESKeychain`'s in-memory store.

**`EnterSpaceUITests/InlineAssistAriUITests`** (XCUITest, macOS, `codeeditor`
scene = the demo `UsageBar.swift`): launches the app with
`-editorAssist.provider ari -editorAssist.ariEndpoint … -editorAssist.ariModel …
-editorAssist.allowRemoteFiles YES` (the demo file is served by a demo remote)
and `ES_UITEST_ARI_TOKEN` in the launch environment; clicks into the editor,
⌘↑ ↓ ⇧⌘→ to select line 2 (`//  UsageBar.swift`), presses ⌘I, types the
instruction into "Describe the change…", clicks Go, waits up to 90 s for
**Accept**, checks the buffer already holds `//  USAGEBAR.SWIFT`, clicks Accept,
and checks the text survived, the rest of the file is untouched, `Lines: 44`
is unchanged and Undo is enabled.

`ES_UITEST_ARI_TOKEN` is a DEBUG, `-UITestMode`-only seam in
`EditorAssistSettings.readToken()`: the ad-hoc .uitest build has no stable code
identity, so a keychain item it wrote would raise a SecurityAgent prompt on the
next rebuild. Production reads the keychain exactly as before.

## What is stubbed, and what is not

- **Real**: Ari's HTTP server, auth, Origin/Content-Type guards, model
  resolution and catalog, message folding, its OpenAI-compatible client
  (including SSE parsing), Enter Space's request/response handling, Keystone's
  prompt bar / proposal / Accept, the undo grouping.
- **Stubbed**: only the model. Ari's OpenAI-compatible provider is configured
  exactly as a user would configure LM Studio or vLLM; the server behind it is
  the deterministic stub.
- **Seeded, not clicked**: Ari's settings (API on, endpoint, selected model)
  arrive as launch arguments / `ARI_LOCAL_API_TOKEN`; the Enter Space settings
  (provider, endpoint, model, remote-files opt-in, token) as launch arguments /
  launch environment. The settings UIs of both apps are covered by their own
  suites; this one is about the wire.

## Not automated

- Ari's own Settings → Local Inference API toggle and token copy (the
  "paste the token into Enter Space" step a user performs once): seeded instead.
- A real model answering (cloud key, Ollama, MLX, Apple Intelligence). None of
  those exist in the guest, and a real model would make the expected text
  non-deterministic.
- Keychain-based token handoff in the UI build (see the seam above). The
  keychain path is exercised by the unit-test host through `ESKeychain`.

## Status (2026-10-21)

- Service round trip (`EditorAssistAriRoundTripTests`, 4 tests) **green in the guest** on
  two consecutive runs: Ari came up with the seeded endpoint, `/v1/models` listed
  `OpenAI-Compatible::esqa::upper`, the curl smoke test and all four tests passed.
- `InlineAssistAriUITests` has not yet been seen green: the guest session was found
  LOCKED (its screen-saver idle timer fired after 20 idle minutes — the "Never" setting
  was not in effect), which makes every window query time out and the app crash inside
  XCTest's snapshot code (`MacFeatureWindowUITests/testCodeEditorWindowOpensTheDemoFile`
  fails identically). After `defaults -currentHost write com.apple.screensaver idleTime
  -int 0` and a loginwindow restart the session was unlocked, but xcodebuild in that
  re-created session could not launch the test host (`INTERNAL ERROR: childPID > 0`,
  `SACSetScreenSaverCanRun returned 22`). Next step: reboot the guest (`sudo reboot`;
  auto-login returns a clean session) and re-run with `ES_ARI_QA_REUSE_BUILDS=1`.
  The suite now skips with a clear message when it finds the session locked.

## Related: Open in Ari Code Session (2026-10-23)

The other direction of the pairing. The file browser's folder context menu
(macOS) has "Open in Ari Code Session", which opens
`ari://code-session?folder=<file URL>`; Ari starts a new Code Session with the
folder as its workspace. Remote folders are passed by their path on the FSKit
volume (`/Volumes/Enter Space/<remote>/<path>`), so the volume must be mounted
and the remote on it; local folders are passed directly. It does not use the
Local Inference API or the token above, and Inline Assist is unaffected. See
`docs/FSKIT.md` §32 and `EnterSpace/Models/AriCodeSessionHandoff.swift`.
