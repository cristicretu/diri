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
- **Running 1.0 agents are never killed.** 1.0's Engine, holder manager and holders run as
  launchd jobs (1.0 #693, #742), outside the app's coalition, so quitting 1.0 for the update
  leaves them running. Odin leaves 1.0's Engine running headless until its last session ends.
  - The cut-over bundle must carry 1.0's last `Contents/Resources/bin/` (dirijord-rs,
    diri-holder, dirijor, dirijor-mcp, diri-ssh-askpass, manifests, remote-helpers) unchanged.
    Running agents start `dirijor-mcp` from that path, and the Engine respawns holders from it.
    Removing it breaks live 1.0 sessions. About 75 MB, dropped one release after the cut-over.
  - Odin's import marks a 1.0 session that is still running as "running in Diri 1.0" and offers
    Resume only after it ends, so one conversation never runs twice. This still has to be built:
    today's importer does not check liveness.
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
3. **Odin before the flip:** "running in Diri 1.0" import, Open at login setting, wake helper
   registration, ssh and shell-script handling (until then those URL types stay undeclared, so
   Launch Services keeps sending them to Terminal rather than to an app that ignores them).
4. **Cut-over: Odin 2.0.0 as `com.dirijor.diri`, on `appcast-v2.json` only**, with
   `architectures: ["arm64"]`, `minimum_system_version: "15.0"`, 1.0's `bin/` and wake helper
   inside. Its Sparkle feed (`DIRI_UPDATE_FEED_URL`) is Odin's, so later updates come from there.
5. One release later, drop 1.0's `bin/` once telemetry shows no 1.0 Engines left.

## Test plan

- Unit: `test_diri1_prefs_read_and_apply` (settings import is read-only and idempotent), the
  import tests listed under "What comes over from 1.0".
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
     agents still run and answer; Odin shows them as running in Diri 1.0; a schedule with
     wake_mac reports wake_ok; logging out and in opens Odin.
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

## What comes over from 1.0

Automatic. A Mac with 1.0's state never sees the welcome: sessions, hosts, notes and settings are
read at launch, and again about every 30 seconds while 1.0 is still used, so sessions started there
later appear too. 1.0's files are only read. A row closed in Odin stays closed, and a row opened in
Odin no longer follows 1.0. What came over is kept in `~/.diri-odin/diri1_rows.json` (sessions,
split tabs, pinned projects) and `diri1_import.json` (hosts, notes, settings).

State folder: `DIRIJOR_APP_SUPPORT`, else `~/Library/Application Support/Dirijor`, else `~/.diri`.
A dev build of 1.0 with its own folder comes over only through that variable.

"Was" is the importer before this change: wrong, dropped or fine.

### People who already use Odin

Builds before this one imported at every launch and kept no list, so the first launch without
`diri1_rows.json` works out what became of each session (`src/diri1_earlier.odin`):

- A terminal or chat already has the conversation: that row stays the only one.
- Its terminal or chat was closed, and 1.0 did not use the session after that: not brought back.
- Settled or snoozed as `d1-<n>`, the old row ids: carried to the new id. Skipped if 1.0 was used
  since that import, because the numbers followed 1.0's order.
- Anything else gets a row. The old build showed these at every launch too, and did not record which
  of them had been closed. Closed now, they stay closed.

### Sessions (`state.json`, `sessions/*/recovery.json`)

Every session becomes a terminal row, in the sidebar, in History and in search. None becomes a chat.

| 1.0 | Was | Now |
|---|---|---|
| id | wrong: new row ids every launch, closed rows came back | kept: one id made from 1.0's, `d1<hash>`, for the row, its terminal and the agent's `DIRI_SESSION_ID` (`r:d1<hash>` for the row of a session on a host) |
| kind | wrong: a shell that once ran an agent became that agent; custom agents became shells | kept: 1.0's kind; custom agents run their own program and arguments |
| cwd, terminalCwd | wrong: paths over 256 bytes cut; the shell's folder ignored | kept |
| projectID | dropped past 32 projects | kept, up to 256 |
| title, titleSource | wrong: could end in half a character | kept; a renamed title is not replaced by the terminal's |
| originatingPrompt | kept as the title when there is no other | same |
| agentSessionID | wrong: 6 agents, some with the wrong flag, some guessing the last conversation | kept, see "Resume" |
| transcriptPath | Pi only | kept: Pi resumes from it, Claude's is checked before resuming |
| accountProfile | dropped | kept: the session starts with the same config folder and login |
| resumability | ignored: "No conversation found" | Claude ids that were never written start under that id instead |
| parent | dropped | kept |
| pinned, and pins made from the sidebar | the second was ignored | kept |
| archivedAt | dropped | kept, under Settled |
| host | dropped | kept: a remote terminal on that host. If Diri can't connect to the address, the row opens a shell here that says so and shows the command to run there |
| createdAt, updatedAt, lastTurnCompletedAt | kept | kept: they order the rows |
| worktreePath, gitBranch | folder used | same; Odin reads the branch from the folder |
| commandRun | dropped | a shell in the same folder that names the command; the command does not run again |
| noteId | not a session | comes with the notes |
| status, needsInput, ports, memory, progress, PR and artifact lists, hibernation, lastSeenAt | dropped | dropped: live facts, read again once the row runs. Unread marks are lost |
| scheduledRun | dropped | dropped: the row stays, without its link to the schedule |
| scrollback of ended sessions (`completed-terminals/`) | dropped | dropped: an agent redraws its conversation when it resumes; an ended shell starts empty |
| order | kept | kept by recency. A manual order of sessions inside a project is dropped |
| split tabs | dropped | kept once, up to 32 tabs; a tab with more panes than Odin allows becomes separate rows |
| named workspaces, window per tab | dropped | dropped: Odin has one sidebar grouped by project |

Limits: 1,024 rows, of which 128 are left free for new work, and 256 projects. Past that the newest
come over, a line on the home screen says how many did not fit, and they appear as rows are closed.

A damaged `state.json` is read as far as it goes, then `state.json.corrupt` and the recovery files
fill the gaps. A recovery file older than a good `state.json` is a session 1.0 closed, and stays closed.

### Resume

| Agent | Arguments | Checked against |
|---|---|---|
| Claude, Gemini, Cursor | `--resume <id>` | installed CLI |
| Codex | `resume <id>` | installed CLI |
| Antigravity | `--conversation <id>` (`--resume` is an alias) | installed CLI |
| OpenCode | `-s <id>` | installed CLI |
| Droid | `--resume <id>` | vendor docs |
| Copilot | `--resume=<id>` | vendor docs |
| Kimi | `--session <id>` | vendor docs |
| Pi | `--session <file>` | 1.0's manifest |
| Hermes, Qoder | `--resume <id>` | 1.0's manifest |
| Kilo | `-s <id>` | 1.0's manifest |
| Aider | `--restore-chat-history` (per folder, its only way) | 1.0's manifest |
| Amp, Cline, Devin, Grok, Kiro, Maki | none by id | start a new conversation, and say so |

- No id recorded: a new conversation with one line that says so. Never "the latest in this folder",
  which can be a different one. 1.0 did not record most Antigravity ids. They are looked up in
  Antigravity's own list, in the same folder, by first prompt, title or a last change within five
  minutes of the session's. That is a match, not a record; two equal matches mean a new conversation.
- Launch arguments, permission mode and model from `agents.json`, and a custom executable path, are
  passed again. So is Diri's MCP server.
- Missing folder or missing agent: a shell, with one line and the exact command to run later.
- An agent that quits leaves its login shell in the same row.
- Remote: nothing connects until the row is opened. If 1.0's helper still runs the session on the
  host, the terminal says so and asks before ending it there.

### Everything else

| 1.0 | Now |
|---|---|
| Projects (local) | kept when they have a session or are pinned; empty ones stay behind, their folders are untouched |
| Projects (remote) | kept as the place of their sessions' rows |
| Project order, collapsed, pinned | kept |
| Notes, with pasted pictures | kept, and followed until edited in Odin. The web-image cache is dropped |
| Hosts (`hosts.json`) | kept: ssh destination. A host removed in Odin stays removed |
| Accounts | kept: logins are used in place, never copied. Profiles on ssh hosts are dropped |
| Schedules | kept (diri1_schedules.odin). One that runs when files arrive in a folder has no match and is dropped, with the reason shown |
| Sharing usage data (`telemetry/config.json`) | kept, before Odin sends anything. Off, missing or unreadable in 1.0 means off here |
| Notifications, sounds, language | kept on a first run |
| Sidebar width, window frame, terminal theme, terminal text size | kept once. Themes without an Odin preset are dropped |
| Titles of conversations renamed in History | kept |
| Agent programs and launch arguments (`agents.json`, `manifests/overrides`) | kept for the sessions that came over. New sessions started in Odin do not use them |
| Custom shortcuts (`shortcut_overrides`), global shortcut | dropped: Odin's shortcuts cannot be changed |
| Launch recipes | dropped: Odin has no recipes. They stay in 1.0's `prefs.json` |
| Default agent, default host | dropped: Odin starts with the last one used |
| Default terminal for ssh links and scripts | dropped: Odin does not open them yet |
| Terminal font family, weights, line height, cursor, ligatures, Option as Meta, paste protection, shell command | dropped: no such settings |
| Window material, interface style, density, horizontal tabs, inspector | dropped: Odin's layout differs |
| Alert routes per event, muted sessions, dock badge, talk with agent, voices | dropped |
| Open at login | same bundle id, so macOS keeps it; see above |
| Hibernation and memory limits | dropped: Odin has neither setting |
| Quick open folders, update channel, skipped version | dropped |
| Tasks between agents (`tasks-v1.sqlite`, `operations-v1.sqlite`) | dropped. An agent that resumes cannot complete a task it was given in 1.0 |
| Message receipts (`message-receipts-v1.sqlite`) | dropped: they only stop a message being typed twice |
| Notification feed (`notifications.sqlite`) | dropped |
| Phone devices (`phone-devices.json`, `phone-access.token`) | kept: the phone gateway reads both files where they are, so a paired phone stays paired |
| Computer use (`computer-use.json`) | dropped: set up again in Odin. macOS keeps the permissions with the bundle id |
| Activity log, usage cache | dropped: usage is computed again from the agents' own transcripts |

Tests: `test_d1_*`, `test_diri1_*` and `test_remote_diri1_session_starts_once`.
`DIRI1_COMPARE_DIR=<copy of 1.0's folder>` makes `test_d1_every_session_has_its_row` compare a real
state session by session.
