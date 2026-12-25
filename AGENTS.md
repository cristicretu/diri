# Diri repository instructions

## Scope

These instructions apply to the whole repository. The app is Diri 2 (Diri Odin), written in
Odin and Metal under `diri-odin/`; read `diri-odin/AGENTS.md` before changing it. It ships on
macOS, Linux and Windows.

Diri 1.0, the Rust workspace that lived under `diri/`, was removed after 0.12.0. Its source,
docs and release scripts are at the `v0.12.0` tag. Do not bring it back into this branch.
Diri 1.0 installs still update from the GitHub release feeds (`appcast.json`,
`appcast-v2.json`, `appcast-diri2-beta.json`), so treat those feeds and the rules in
`diri-odin/docs/cutover.md` as a live contract.

## Repository map

- `diri-odin/`: the app. `build.sh` (macOS), `build_linux.sh`, `build_windows.ps1`; tests in
  `src/*_tests.odin`; release and cut-over scripts in `scripts/`; app icons and entitlements in
  `assets/`; the Homebrew cask in `packaging/homebrew/`.
- `diri-odin/scripts/appcast.py`: the tool that writes Diri 1.0's update feeds. Releases that
  reach 1.0 users go through it (`diri-odin/docs/diri1-updater.md`).
- `ios/`: the iPhone app. It talks to the phone gateway in Diri Odin (`diri-odin/src/phone_*.odin`).
- `website/`: diri.sh, including the archived Diri 1.0 docs under `docs-src/1.0/`.
- `telemetry/`: the ingest Worker and the `diri-debug` CLI. `telemetry/TELEMETRY.md` is the
  record and upload contract.
- `push/`: the stateless APNs signer Worker (no database or npm dependencies) that forwards "a session needs you" notifications from paired Macs to the iPhone app.
- `updates-mirror/`: the Worker that mirrors the 1.0 update feeds for networks that cannot
  reach GitHub.

## Build and verification

From `diri-odin/`:

```sh
./build.sh --test             # macOS
./build_linux.sh --test       # Linux
./build_windows.ps1 -Test     # Windows
```

Without `--test` each builds the app. `odin test src` with `-define:ODIN_TEST_NAMES=diri.test_x`
runs one test. `scripts/big_copies.py` finds lines that would take the compiler minutes; CI runs it.
Check the other platforms compile with `odin check src -target:linux_amd64 -no-entry-point` and `-target:windows_amd64`.
From the repository root, `./scripts/check.sh` runs the shell, feed and license checks.

Tests must not need a developer's real SSH host, accounts or Diri state; point `HOME` at a
scratch folder. Anything that needs a real remote host must be opt-in and document its
environment variables and cleanup.

## Change discipline

- Keep stored formats and protocols versioned and additive; Diri 2 reads Diri 1.0's state and
  phone pairing files in place.
- Never log credentials, authentication responses, full environments, agent prompts, or
  payloads that may contain secrets.
- Never request elevation or host-wide configuration: no `sudo`, package installation, system
  services, or persistent login items the user did not ask for.
- Attach pull request screenshots with `gh pr create --attach` or `gh pr edit --attach`. Do not
  push a branch per pull request for them (`pr-assets/*`, `visuals/*`): auto-delete never removes
  those. If `--attach` can't be used, add the files to the shared `pr-images` branch and link them
  by commit. Never delete, squash or force-push `pr-images`; older pull requests load from it.
- Keep unrelated user changes intact. Do not rewrite historical documents merely to make them
  match the current direction.
- Add production dependencies only when they materially reduce risk; explain the tradeoff in
  the change.
