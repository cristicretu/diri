# Cut-over: Diri 1.0 updates into Diri Odin

Goal: a Diri 1.0 user on an Apple silicon Mac gets an ordinary update, and the app that opens is
Odin, with the same name, icon, permissions, login item, wake helper and settings, and with every
1.0 agent still running.

Status: built and rehearsed with scratch copies, nothing published. `scripts/package_cutover.sh 2.0.0`
makes the release files, `scripts/rehearse_cutover.sh` installs them over a copy of 1.0 with 1.0's
own updater. The default build is unchanged: `com.diri.odin`, "Diri Odin". Publishing waits for the
owner's approval and for 1.0's 0.12.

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
  TCC on this Mac). The list by hand below confirms it before release.
- The bundle is `diri.app` in both the zip and the DMG, so dragging the DMG's copy to
  Applications replaces 1.0 in Finder too.
- CFBundleVersion is `YYYYMMDD01`. It must stay above 1.0's (`20261119.210318` for 0.11.6): Launch
  Services opens the copy with the highest one, and an old 1.0 may still be on the disk.
  `package_cutover.sh` refuses a lower number.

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
- Decision: Odin never appears in today's `appcast.json`. A 1.0 point release (0.12) reads a
  second feed first, whose rows carry `architectures`, and skips rows that do not list this Mac's
  CPU (`diri/UPDATING.md`, "Two feeds"). Old clients keep reading `appcast.json`, where the only
  new entry is 0.12 itself (universal), so everyone first lands on 0.12.
- Only 0.12 and later can install Odin, whatever feed they read. Sparkle's framework contains
  symbolic links; 0.11.x refuses any archive with a link, 0.12 accepts relative ones that stay
  inside the bundle.
- Intel users stay on the 1.0 line. They keep getting 1.0 fixes on both feeds and are never
  offered Odin. Settings, General, Updates tells them which newer release needs Apple silicon.
- Linux and Windows 1.0 users are unaffected as long as `latest` stays on 1.0 (next section).

### Release channels

Both lines publish to `cristicretu/diri`.

| Read by | URL | Must hold |
|---|---|---|
| macOS 1.0 before 0.12; 0.12 only if the second feed is a 404 | `releases/latest/download/appcast.json` | universal 1.0 builds only |
| macOS 1.0 from 0.12 | `releases/download/updates/appcast-v2.json` | 1.0 rows, plus Odin rows with `architectures: ["arm64"]` |
| Linux 1.0 | `releases/latest/download/linux-release.json` | 1.0 |
| Windows 1.0 | `releases/latest/download/appcast-windows-*.json` | 1.0 |
| Website, README, the download mirror's first feed | `releases/latest` | 1.0 |
| Odin itself (Sparkle) | `releases/download/odin-latest/diri-appcast.xml` | Odin 2.x |
| Odin betas (Sparkle) | `releases/download/odin-latest/odin-appcast.xml` | `com.diri.odin` builds |
| Homebrew's version check | any tag like `v1.2.3` | see below |

The rules:

1. `latest` is always a 1.0 release. Every Odin release is created with `--latest=false`. If one
   became `latest`, every 1.0 feed above would be a 404 at once, on all three systems.
2. An Odin release is tagged `v2.x.y` and its zip is `diri-2.x.y-arm64.zip`. 1.0's update mirror
   serves only `v<version>/diri-*.zip`. No Odin file is called `universal`.
3. `appcast-v2.json` always starts from the published one, so the 1.0 rows stay: 0.12 on Intel
   reads nothing else.
4. Homebrew's `diri` cask takes any `vX.Y.Z` tag for a new 1.0 version, so it is split by CPU
   before the first `v2` tag exists (`diri/packaging/homebrew/README.md`, "When Odin takes over on
   Apple silicon").

`scripts/check_release_channels.py` checks 1 to 4 against GitHub, read only, and
`package_cutover.sh` runs it before building and on the finished feed. Rule 4 is a warning there,
because Homebrew merges that change, not us. Run it once more after publishing.

Later: when 1.0 no longer gets releases, `latest` still stays on its last release, or Linux and
Windows stop finding their feeds. The website's macOS button needs its own arm64 link to the Odin
DMG on the day of the cut-over, and the mirror has to be deployed with `/appcast-v2.json`.

### First launch as diri

- **State.** Keep `~/.diri-odin`. Odin imports 1.0 read-only (projects, sessions, hosts, notes,
  settings) and never moves 1.0's folders, so rolling back to 1.0 finds them as they were, with
  one exception: schedules (see Rollback). No rename: one folder per app is simpler than a migration that both apps must agree on.
- **Running 1.0 agents are never killed.** 1.0's holder manager and its agents are launchd jobs
  (1.0 #693, #742), outside the app's coalition. The Engine is a direct child of the app, not a
  launchd job. Quitting 1.0 for the update sends it `daemon.shutdown_if_idle`: with a live session
  it refuses and keeps running without the app, otherwise it leaves with its manager. An Engine
  left behind exits by itself after 10 minutes with no live session, no enabled schedule and no
  client.
  - The cut-over bundle carries 1.0's last `Contents/Resources/bin/` and the wake helper's plist
    unchanged, byte for byte and with their own signatures (78 MB on disk). An Engine that is
    still up starts diri-holder, the manifests, remote-helpers and diri-ssh-askpass from there.
    `dirijor` and `dirijor-mcp` are different: the Engine copies them to
    `~/Library/Application Support/Dirijor/bin` and gives agents that path, so running agents do
    not depend on the bundle for them.
  - Programs already running from the old bundle keep running: the swap renames it and it stays on
    the disk at `diri.app.diri-previous`.
  - A 1.0 session that still runs is the same live terminal in Odin: the daemon connects to its
    holder (src/d1_holder.odin), so the agent keeps its process and its screen. When it ends, the
    row resumes in a terminal of Odin's. One conversation never runs twice.
    `scripts/d1_live_e2e.py` checks this against 1.0's real binaries.
  - If the Engine outlives 1.0's app by 10 s, Odin's daemon asks it to exit (`daemon.shutdown`,
    which leaves the holders alone) and takes the schedules (src/d1_engine_stop.odin). It is left
    running while 1.0's app is open, and while a schedule Odin can't run (a folder trigger, every
    minute) is on there. After that, running agents' `dirijor` tools and hooks fail harmlessly
    until the agent is restarted in Odin; neither can start an Engine.
- **Background jobs.** No renames. Odin's jobs are `dev.diri-odin.*` and do not collide with 1.0's.
  The BTM trap (1.0 #648: macOS kills an app's background processes when the bundle path is
  missing or half-copied as it exits) does not bite: 1.0's updater swaps by rename after 1.0 has
  exited, and Odin's daemon starts through a relay launchd job (daemon_launchd.odin), as 1.0
  #742 does. Never rewrite the bundle in place while sessions run.
- **Login item.** 1.0's "Open at login" (SMAppService main app) is keyed by bundle id, so it now
  opens Odin. Settings, General has the same switch. It shows what macOS says, never a saved
  wish, and links to System Settings when the person turned it off there.
- **Wake helper.** Odin's schedules use 1.0's helper socket
  (`/var/run/com.dirijor.diri.wake.sock`, schedules_daemon.odin). Its approval in Login Items
  belongs to `com.dirijor.diri` and to the plist at
  `Contents/Library/LaunchDaemons/com.dirijor.diri.wake.plist`, which runs
  `Contents/Resources/bin/diri-wake-helper`. Both ship unchanged, so the approved helper should
  keep working with no new prompt. Someone who never approved it is offered "Set up" on a schedule
  with "Wake the Mac for each run", and nowhere else.
- **Links and scripts.** ssh, telnet and x-man-page links and shell-script documents open in an
  Odin terminal, as in 1.0. The program gets an argument list, never a command line, and runs once:
  the daemon does not save it, so the terminal comes back as a plain shell after a restart. The
  beta (`com.diri.odin`) declares none of these, so it takes no links from 1.0 or Terminal.
- **Computer use.** Accessibility and Screen Recording are held by the program macOS holds
  responsible for the driver. That is Odin's daemon, the bundle's main executable with identity
  `com.dirijor.diri`, so 1.0's grants should apply. Not seen on a live permission database yet.

### Two Odins on one Mac

A beta tester has `Diri Odin.app` (`com.diri.odin`) and gets the cut-over build at `diri.app`. Both
use `~/.diri-odin`, its one daemon and the same saved layout (src/odin_copies.odin):

- The newest bundle's daemon serves both. The other copy's daemon hands over in place, so agents
  and terminals keep running and the beta can be deleted.
- One window at a time. The cut-over build asks a running beta to quit; a beta opened while the
  cut-over build runs brings that one forward and leaves. So a beta left in Login Items opens
  the new app.
- The browsers' connection files that point at a deleted beta are rewritten.
- Permissions granted to `com.diri.odin` do not carry over. 1.0's do.
- 1.0 next to a beta is untouched.

### What else names 1.0's files

| Reference | During the carry | After `bin/` is dropped |
|---|---|---|
| `dirijor` linked into PATH from the bundle | works; with no Engine it fails and starts none | the link dangles |
| `dirijor-mcp` in MCP settings and agent hooks | 1.0 writes the copy in its data folder, not the bundle | that copy stays while the data folder does |
| `dirijor-mcp` given by hand as a bundle path | works | breaks |
| Homebrew's `uninstall launchctl: com.dirijor.diri.wake` | right | right, the helper stays |

`dirijor` and `dirijor-mcp` only talk to 1.0's Engine, which only the 1.0 app starts, so nothing
here can bring 1.0 back. Proposal for the release that drops `bin/`: keep
`Contents/Resources/bin/diri-wake-helper` (its plist names it), and put a small `dirijor` there
that says 1.0 was replaced and exits with an error, so an old link explains itself.

### 1.0's data folder

`~/Library/Application Support/Dirijor` stays. It is what makes going back possible, and it holds
notes and saved logins. On the owner's Mac it is 473 MB: logs 169, voices 137, computer use 52,
bin 23, notes 6, telemetry 3. Nothing deletes it. Odin may offer to move it to the Trash, with its
size, when all of these are true: `bin/` is dropped, no 1.0 Engine answers, 30 days passed since
the update, and nothing in Odin still reads from it (sessions not yet resumed, 1.0's notes). The
offer is not built.

### Rollback

- **Within a week of the update:** quit diri, then in Applications rename `diri.app` to something
  else and `diri.app.diri-previous` to `diri.app`. Renames only, never a copy over the running
  path. Odin owns that folder and deletes it 7 days after the update, not after the 20 seconds
  1.0 uses. 1.0 0.12 does use 20 seconds, so don't give Odin the `.diri-previous` name.
- **Later:** drag `diri.app` from the last 1.0 DMG over it. Same bundle id and team, so permissions
  stay.
- **To keep 1.0:** it downloads Odin again at its next check and installs it at the next quit. Turn
  "Update automatically" off right after going back, or withdraw the row from `appcast-v2.json` (that stops the offer for everyone).
- **What 1.0 finds:** its data as it was, except schedules. Once 1.0's Engine is closed, Odin runs
  1.0's schedules and turns each one off inside `schedules-v1.sqlite`, so it never runs twice
  (src/diri1_takeover.odin). After going back they are off: turn them on again in 1.0. Nothing
  else is written. The rehearsal compares every file.
- Sessions started in Odin stay in `~/.diri-odin`, and 1.0 doesn't show them. Their conversations
  are in the agents' own history.
- Odin's own Sparkle feed never offers a 1.0 build: versions only go up.
- There is no "Go back to Diri 1.0" menu item.

## Order of releases

1. **1.0 0.12 (universal), on `appcast.json`.** Creates the `updates` prerelease with
   `appcast-v2.json`, honours `architectures`, accepts links inside a bundle, keeps the previous
   bundle, and lets its Engine exit when nothing needs it. Wait until most people run it.
2. **Odin betas, `com.diri.odin`, on Odin's own Sparkle feed** (odin/updater). Side by side with
   1.0; nothing of 1.0's changes.
3. **Homebrew's cask split by CPU**, merged before any `v2` tag is pushed. Deploy the update mirror
   with `/appcast-v2.json`.
4. **Cut-over: Odin 2.0.0 as `com.dirijor.diri`, on `appcast-v2.json` only.**
   `NOTARIZE=1 scripts/package_cutover.sh 2.0.0`, then
   `scripts/rehearse_cutover.sh dist/cutover-2.0.0`, then the list below by hand, then the publish
   commands the first script prints. The feed row is last: that is the moment people get it, and
   taking the row out again withdraws it.
5. One release later, drop 1.0's `bin/` except the wake helper, once telemetry shows no 1.0 Engines.

## Test plan

### One command

`scripts/rehearse_cutover.sh [<package folder>]` needs a checkout of 1.0 with the 0.12 updater
(`DIRI_UPDATER_SRC`). It works on copies in scratch folders with a scratch home, opens no window
and registers nothing. It checks:

- 1.0's real updater code, on a local feed: Apple silicon is offered Odin, Intel is not, and a build
  that is not notarized is refused for exactly that reason.
- The swap by 1.0's own helper script while a 1.0 program runs from the old bundle: same path and
  id, same signing requirement, entitlements, usage strings, links and documents, higher build
  number, `bin/` and the wake helper byte for byte, the old bundle kept.
- Odin's first launch, headless, on a made-up 1.0 home: sessions and projects come over, 1.0's
  files are byte-identical. Then the daemon: exactly one file changes, the schedules.
- A link's program runs once with its arguments as given and not again after a restart. The daemon
  moves from a beta to the new copy with its terminals.
- Going back by rename gives the same 1.0 app, byte for byte.

For a build that isn't notarized the script skips 1.0's Gatekeeper step for the swap, and says so.
Run it on the notarized files before publishing; then nothing is skipped up to the swap.

Also: `scripts/check_release_channels.py --self-test`, and the unit tests in open_handler.odin,
login_items.odin, odin_copies.odin and diri1_takeover_tests.odin.

### By hand, on a second account

macOS decides these, and no script here may touch them. Use a second macOS user account and the
notarized build:

1. Install 1.0 0.12 there. Grant Accessibility, Screen Recording, Microphone, Speech Recognition and
   notifications, turn on Open at login, approve the wake helper, make diri the app for ssh links,
   add a schedule that wakes the Mac, start three agents (one Claude, one Codex, one remote).
2. Let 1.0 update to Odin from a private feed row, through its own Updates screen. This is also the
   first real Gatekeeper check of the download.
3. No permission prompt appears, and System Settings shows one "diri" under each permission and in
   Login Items, still on.
4. The three agents still run and answer. Computer use clicks and takes a screenshot. Dictation
   works. A notification arrives.
5. `open ssh://localhost` in Terminal and a double click on a `.command` file open Odin.
6. Settings, General, Open at login is on. Turn it off and on; System Settings follows. Log out and
   in: Odin opens.
7. The schedule with the sleeping Mac wakes it and runs once.
8. Quit and reopen while agents run; restart the Mac.
9. Go back to 1.0 by renaming. Steps 3 and 4 hold, schedules are off.
10. On an Intel Mac: 0.12 offers nothing and says the newer release needs Apple silicon.
11. With a beta installed too: the beta quits, its agents keep running, then delete it.

## Owner decisions

1. Approve the flip: Odin 2.0.0 ships as `com.dirijor.diri`, named "diri".
2. Approve the two-feed gate (0.12 first, Odin only on `appcast-v2.json`) and Intel staying on 1.0.
3. Approve carrying 1.0's `bin/` (78 MB on disk) for one release so live agents survive.
4. Keep `~/.diri-odin` as Odin's state folder (no rename).
5. Keep 1.0's bundle for 7 days after the update (about 200 MB), rather than 20 seconds.
6. Submit the Homebrew change (its rules want it reviewed and answered by a person).

## Permissions: 1.0 and Odin

| | Diri 1.0 | Odin now |
|---|---|---|
| Microphone usage string + `audio-input` entitlement | yes | yes (entitlement via package_beta.sh) |
| Speech recognition usage string | yes | yes |
| Notifications (asked when first needed), alert style "alert" | yes | yes (alert style and usage string added) |
| Accessibility, Screen Recording (computer use; asked from its setup only) | yes | yes |
| Apple Events, camera, contacts, calendars, Full Disk Access | no | no |
| Files and Folders | asked by macOS when an agent opens them | same |
| Open at login (SMAppService main app) | yes | yes |
| Wake helper (SMAppService daemon) | registers it | yes, the same helper; only in the cut-over build |
| URL schemes ssh, telnet, x-man-page; shell-script documents | yes | yes, only in the cut-over build |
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
