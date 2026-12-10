# Cut-over: Diri 1.0 updates into Diri Odin

Goal: a Diri 1.0 user on an Apple silicon Mac gets an ordinary update, and the app that opens is
Odin, with the same name, icon, permissions, login item, wake helper and settings, and with every
1.0 agent still running.

Status: the icon, Info.plist parity, settings import and the build switch are done (default build
is unchanged: `com.diri.odin`, "Diri Odin"). The bundle id flip and the release steps below wait
for the owner's approval.

## Decisions

### Bundle id: Odin ships as `com.dirijor.diri`, named "diri", at 1.0's path

- Build with `DIRI_BUNDLE_ID=com.dirijor.diri` (odin/updater's setting). build.sh then also names
  the app "diri" (CFBundleName, CFBundleDisplayName, usage strings). No other setting is needed.
- Why: macOS keys everything a user granted to the bundle id plus the code signature.
  - Privacy grants (Accessibility, Screen Recording, Microphone, Speech, Files and Folders) are
    stored by TCC as the app's bundle id with its designated requirement (csreq), and rechecked
    against the running code.
  - Notification permission, the login item and the approved wake helper (Background Task
    Management) are keyed by bundle id and team.
  - Default-app choices made through Launch Services (ssh, shell scripts) are keyed by bundle id.
- Checked, not assumed: the cut-over build's designated requirement is byte-for-byte 1.0's:
  `identifier "com.dirijor.diri" and anchor apple generic and … leaf[subject.OU] = A56RVNJ69X`.
  `codesign --verify -R=<1.0's requirement>` passes on the flip build and fails on today's
  `com.diri.odin` build. 1.0's updater also requires the same identifier and team, so it would
  refuse any other id.
- Certainty: high that grants carry over without a prompt; it is the same check Sparkle and
  1.0's own updates rely on every release. Not yet seen on a live TCC database (we may not touch
  TCC on this Mac). The rehearsal below confirms it before release.
- The bundle can stay `Diri Odin.app` in build/. 1.0's updater takes the only `.app` in the zip
  and puts it at the path 1.0 already runs from, whatever the zipped bundle is called. For
  people who download the DMG, name it `diri.app` so it replaces 1.0 in Finder.

### Delivery: 1.0's own updater, behind an architecture gate

- 1.0 does not use Sparkle. It reads
  `https://github.com/cristicretu/diri/releases/latest/download/appcast.json` (entries: version,
  url, size, sha256, minimum_system_version), checks the zip (newer semver, codesign strict, same
  team and bundle id, Gatekeeper, CFBundleShortVersionString equals the feed version), stages it
  and swaps it in by rename after 1.0 exits (`diri-updater/src/install.rs`).
- Odin is arm64-only. 1.0 is universal, and the feed has no architecture field. Old 1.0 clients
  ignore unknown fields, so no field we add can stop them.
- `minimum_system_version` does not help: 1.0 already requires macOS 15, so every 1.0 user is
  above Odin's floor (14). The only property to gate on is the CPU.
- Decision: Odin never appears in today's `appcast.json`. A 1.0 point release (0.12) moves 1.0
  to a second feed, `appcast-v2.json`, whose entries carry `architectures`, and skips entries
  that do not list this Mac's CPU. Old clients keep reading `appcast.json`, where the only new
  entry is 0.12 itself (universal), so everyone first lands on 0.12.
- Intel users stay on the 1.0 line. They keep getting 1.0 fixes on both feeds and are never
  offered Odin. The 1.0 app tells them once that new features are on Apple silicon only.
- Linux and Windows 1.0 users are unaffected: they use their own feeds and builds.

### First launch as diri

- **State.** Keep `~/.diri-odin`. Odin imports 1.0 read-only (projects, sessions, hosts, notes,
  settings) and never moves or edits 1.0's folders, so rolling back to 1.0 finds them as they
  were. No rename: one folder per app is simpler than a migration that both apps must agree on.
- **Running 1.0 agents are never killed.** 1.0's holder manager and agents run as launchd jobs
  (1.0 #693, #742), outside the app's coalition, so quitting 1.0 for the update leaves them
  running. Its Engine is a child of the app and may or may not outlive it: nothing here depends
  on that. If it did, and 1.0's app stays gone for 10 s, Odin's daemon asks it to exit
  (`daemon.shutdown`, which leaves the holders alone) and takes the schedules once it has
  (src/d1_engine_stop.odin). It is left running while 1.0's app is open, and while a schedule that
  Odin can't run (a folder trigger, every minute) is on there.
  - The cut-over bundle must carry 1.0's last `Contents/Resources/bin/` (dirijord-rs,
    diri-holder, dirijor, dirijor-mcp, diri-ssh-askpass, manifests, remote-helpers) unchanged.
    Running agents start `dirijor-mcp` and the `dirijor hook` command from that path. Without an
    Engine both fail at once and harmlessly; neither can start one. Removing it breaks live 1.0 sessions. About 75 MB, dropped one release after the cut-over.
  - A 1.0 session that still runs is the same live terminal in Odin: the daemon connects to its
    holder (src/d1_holder.odin), so the agent keeps its process and its screen. When it ends, the
    row resumes in a terminal of Odin's. One conversation never runs twice. Not covered: sessions
    on a remote host, which aren't imported. `scripts/d1_live_e2e.py` checks all of this against
    1.0's real binaries.
- **Background jobs.** No renames. Odin's jobs are `dev.diri-odin.*` and do not collide with 1.0's.
  The BTM trap (1.0 #648: macOS kills an app's background processes when the bundle path is
  missing or half-copied as it exits) does not bite: 1.0's updater swaps by rename after 1.0 has
  exited, and Odin's daemon starts through a relay launchd job (daemon_launchd.odin), as 1.0
  #742 does. Never rewrite the bundle in place while sessions run.
- **Login item.** 1.0's "Open at login" (SMAppService main app) is keyed by bundle id, so it now
  opens Odin. Odin has no setting to turn it off yet; add one before the flip.
- **Wake helper.** Odin's schedules already use 1.0's helper socket
  (`/var/run/com.dirijor.diri.wake.sock`, schedules_daemon.odin). Its approval in Login Items
  belongs to `com.dirijor.diri` and to the plist at
  `Contents/Library/LaunchDaemons/com.dirijor.diri.wake.plist`, which runs
  `Contents/Resources/bin/diri-wake-helper`. The cut-over bundle ships both unchanged, so the
  approved helper keeps working with no new prompt. Odin still needs its own "Register" path for
  new installs.

### Rollback

- Download the last 1.0 DMG from GitHub releases and drag it over `diri.app`. It is the same
  bundle id and team, so permissions stay. 1.0's state was never written by Odin, so 1.0 opens
  as it was at the update.
- 1.0's updater deletes `diri.app.diri-previous` after a good swap. 0.12 should keep it for one
  launch instead, so a "Go back to Diri 1.0" item in Odin can swap it back by rename.
- Odin's own Sparkle feed must never offer a 1.0 build: versions only go up.

## Order of releases

1. **1.0 0.12 (universal), on `appcast.json`.** Reads `appcast-v2.json` from then on, honours
   `architectures`, keeps the previous bundle after an update, and lets its Engine exit when it
   has no sessions left once the app is gone.
2. **Odin betas, `com.diri.odin`, on Odin's own Sparkle feed** (odin/updater). Side by side with
   1.0; nothing of 1.0's changes.
3. **Odin before the flip:** Open at login setting, wake helper
   registration, ssh and shell-script handling (until then those URL types stay undeclared, so
   Launch Services keeps sending them to Terminal rather than to an app that ignores them).
4. **Cut-over: Odin 2.0.0 as `com.dirijor.diri`, on `appcast-v2.json` only**, with
   `architectures: ["arm64"]`, `minimum_system_version: "15.0"`, 1.0's `bin/` and wake helper
   inside. Its Sparkle feed (`DIRI_UPDATE_FEED_URL`) is Odin's, so later updates come from there.
5. One release later, drop 1.0's `bin/` once telemetry shows no 1.0 Engines left.

## Test plan

- Unit: `test_diri1_prefs_read_and_apply` (settings import is read-only and idempotent), the
  existing `test_diri1_*` import tests.
- Signature: `DIRI_BUNDLE_ID=com.dirijor.diri ./build.sh --release`, then
  `codesign --verify -R="$(codesign -d -r- ~/Applications/diri.app | sed -n 's/^designated => //p')"`
  on the result. Done for this change.
- Feed: 1.0 updater tests for `architectures` (missing = allowed for old entries, `["arm64"]`
  refused on x86_64), and that an `appcast.json` with an arm64-only entry is never published
  (CI check on the release script).
- End-to-end rehearsal, on a second macOS user account (not the owner's), with scratch copies:
  1. Install 1.0 0.11.6 in that account, grant Accessibility, Screen Recording, Microphone and
     notifications, turn on Open at login, approve the wake helper, start three agents (one
     Claude, one Codex, one remote).
  2. Point 1.0 at a local feed (the updater's test mirror) that offers 0.12, then the cut-over
     build. Update twice.
  3. Check: no permission prompt; System Settings still lists "diri" under each grant; the three
     agents still run and answer; the two local ones are open in Odin as the
     same terminals, with the same process ids; a schedule with wake_mac reports wake_ok; logging out and in opens Odin.
  4. Roll back with the 1.0 DMG; check the same list on 1.0.
  5. Repeat step 2 on an Intel Mac (or with the architecture forced to x86_64 in the 1.0 test
     build): it must stay on 0.12.

## Owner decisions

1. Approve the flip: Odin 2.0.0 ships as `com.dirijor.diri`, named "diri".
2. Approve the two-feed gate (0.12 first, Odin only on `appcast-v2.json`) and Intel staying on 1.0.
3. Approve carrying 1.0's `bin/` (about 75 MB) for one release so live agents survive.
4. Keep `~/.diri-odin` as Odin's state folder (no rename).

## Permissions: 1.0 and Odin

| | Diri 1.0 | Odin now |
|---|---|---|
| Microphone usage string + `audio-input` entitlement | yes | yes (entitlement via package_beta.sh) |
| Speech recognition usage string | yes | yes |
| Notifications (asked when first needed), alert style "alert" | yes | yes (alert style and usage string added) |
| Accessibility, Screen Recording (computer use; asked from its setup only) | yes | yes |
| Apple Events, camera, contacts, calendars, Full Disk Access | no | no |
| Files and Folders | asked by macOS when an agent opens them | same |
| Open at login (SMAppService main app) | yes | no setting yet |
| Wake helper (SMAppService daemon) | registers it | uses 1.0's; cannot register it |
| URL schemes ssh, telnet, x-man-page; shell-script documents | yes | not yet (no handler) |
| `diri://` | none | none |
| Localizations en, zh-Hans, es; developer-tools category | yes | yes (added) |
| Icon: Assets.car (`diri`), icon.icns fallback; dev builds `diri-dev` | yes | yes (added) |

## Settings: what comes over from 1.0

Imported (read-only, safe to run twice): projects and sessions with resume, archived state,
hosts (ssh target), notes, notifications on/off, sounds on/off, sidebar width (new), schedules
(odin/switch-over).

Not imported, with the reason:

- Accounts: Odin keeps its own login slots. 1.0's Claude stores are Keychain items named after
  1.0's folder; reusing them needs an account that points outside Odin's folder. Credentials are
  never copied.
- Terminal theme, font and window material: Odin has no matching settings.
- Per-event alert routes, dock badge, talk-with-agent settings: different model in Odin.
- Conversation titles renamed in 1.0: Odin has no per-conversation title store yet.
- Window placement and sidebar order: Odin's layout differs; it starts with its own.
- Usage history: Odin recomputes it from the agents' own transcripts, so nothing is lost.
- Agent catalog choices (which agents show in quick create): Odin's catalog differs.
- Keybindings: 1.0 has no custom keybindings to carry.
