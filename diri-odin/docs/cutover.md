# Cut-over: Diri 1.0 updates into Diri Odin

Goal: a Diri 1.0 user gets an ordinary update, and the app that opens is Odin, with the same name,
icon, permissions, login item, wake helper and settings, and with every 1.0 agent still running.
They can go back, with the sessions they made in Odin.

It starts as a pilot: 1.0 (0.12) has a third update channel, **Diri 2 beta**, and only people who pick
it are offered Odin. Offering it to everyone is a separate, later step with its own switch.

Status (2026-12-12): published for everyone. Diri 2.0.1 is release `odin-v2.0.1`, and
`appcast-v2.json` offers it to every Mac on 1.0 0.12 or later with an `"everyone": true` row. The
pilot (`odin-v2.0.0`, the Diri 2 beta channel) came first. What each kind of 1.0 install gets now
is under "Who is moved, and how".

| Script | What it does |
|---|---|
| `scripts/release.sh X.Y.Z --notes <file>` | releases X.Y.Z to everyone: Mac, Homebrew, then Linux and Windows ([releasing.md](releasing.md)) |
| `scripts/package_cutover.sh 2.0.0` | makes the pilot's release files (`--everyone`: the general release) |
| `scripts/rehearse_cutover.sh` | installs them over a copy of 1.0 with 1.0's own updater |
| `scripts/go_back_e2e.py` | the whole way there, back and there again, with the real programs of both |

The default build is unchanged: `com.diri.odin`, "Diri Odin".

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

### Delivery: 1.0's own updater, behind a channel

- 1.0 does not use Sparkle. It reads a JSON feed, checks the zip (newer semver, codesign strict, same
  team and bundle id, Gatekeeper, CFBundleShortVersionString equals the feed version), stages it
  and swaps it in by rename after 1.0 exits (`diri-updater/src/install.rs`).
- Only 0.12 and later can install Odin. Sparkle's framework contains symbolic links; 0.11.x refuses
  any archive with a link, 0.12 accepts relative ones that stay inside the bundle. 0.11.x also reads
  only `appcast.json`, where Odin never appears. So everyone first lands on 0.12.
- **The pilot.** 0.12's "Diri 2 beta" channel reads the stable feed plus `appcast-diri2-beta.json`.
  Nobody else reads that file. With no such file, or an empty one, the channel behaves like Stable.
- **A second lock.** On every other channel 0.12 drops any row whose major version is 2 or higher,
  in whatever feed it stands, unless the row says `"everyone": true`. A pilot row put into
  `appcast-v2.json` by mistake reaches no one. The scripts refuse it too.
- **The choice is spent by the update.** Installing Odin puts 1.0's channel back to Stable, so someone
  who goes back stays on 1.0 until they pick the beta again.
- **For everyone, later:** `scripts/package_cutover.sh <version> --everyone` writes the row to
  `appcast-v2.json` with that mark.
- **Intel.** Odin is built for Apple silicon and Intel in one app (`DIRI_ARCHS`, default both), and the
  feed row lists what the zip was built for; 0.12 skips a row without this Mac's CPU. Nobody has run
  Odin on an Intel Mac with this build yet: see "Owner decisions". `DIRI_ARCHS=arm64` keeps Intel Macs
  on 1.0, where Settings tells them the newer release needs Apple silicon.
- Linux 1.0 has no updater at all and Windows 1.0 was never released, so neither can be moved by a
  feed (see "Who is moved, and how").

### Release channels

Both lines publish to `cristicretu/diri`.

| Read by | URL | Must hold |
|---|---|---|
| macOS 1.0 before 0.12; 0.12 only if the second feed is a 404 | `releases/latest/download/appcast.json` | universal 1.0 builds only |
| macOS 1.0 from 0.12 | `releases/download/updates/appcast-v2.json` | 1.0 rows; Odin rows only for everyone, with `"everyone": true` |
| macOS 1.0 from 0.12 on the Diri 2 beta channel, besides the row above | `releases/download/updates/appcast-diri2-beta.json` | the pilot's Odin builds, or nothing |
| macOS 1.0 on the nightly channel (0.12 also reads `appcast-v2.json` for a newer major) | `releases/download/nightly/appcast.json` | nightlies, and the newest 1.0 release from 0.12 on |
| Scripts and people choosing a Linux 1.0 package (no app reads it) | `releases/latest/download/linux-release.json` | 1.0 |
| Nobody: no Windows 1.0 release was published | `releases/latest/download/appcast-windows-*.json` | nothing |
| The download mirror's first feed | `releases/latest` | 1.0 |
| Odin itself (Sparkle) | `releases/download/odin-latest/diri-appcast.xml` | Odin 2.x |
| Odin betas (Sparkle) | `releases/download/odin-latest/odin-appcast.xml` | `com.diri.odin` builds |
| Homebrew's version check | tags like `v1.2.3`; after the change, `odin-v1.2.3` | see below |

The rules:

1. `latest` is the newest general Odin release (from 2.0.4, 2026-12-13), and it carries unchanged
   copies of 1.0's `appcast.json`, `linux-release.json` and its sigstore bundle. Every Odin release
   is created with `--latest=false`; a general release gets the copies first and only then
   `gh release edit --latest` (`package_cutover.sh --everyone` prints the steps). If `latest` ever
   lacked them, every 1.0 feed above would be a 404 at once, on all three systems.
2. Every Odin release is tagged `odin-v2.x.y`: a pilot build as a prerelease, the general release as
   an ordinary one. The zip is `diri-2.x.y-mac.zip`.
3. `appcast-v2.json` always starts from the published one, so the 1.0 rows stay: 0.12 reads them
   there.
4. Homebrew. BrewTestBot bumps the `diri` cask by itself whenever a `vX.Y.Z` tag carries
   `diri-X.Y.Z-universal.dmg`. So each general release also gets a second release, `vX.Y.Z`,
   `--latest=false`, with only the Mac DMG copied under that name (2.0.1 was the first). Never for a
   pilot build. Nothing to submit to Homebrew; `packaging/homebrew/README.md` "Diri 2" is only needed
   if the cask should ever move to `odin-v` tags.

`scripts/check_release_channels.py` checks 1 to 3 against GitHub, read only, and
`package_cutover.sh` runs it before building and on the finished feed. Run it once more after
publishing.

Later: 1.0 gets no more releases, so the 1.0 feed files are copied forward from one `latest` to the
next, or every Mac before 0.12 stops finding its feed. The website and README list the newest
`odin-v` release themselves rather than use `latest`. The update mirror serves `appcast-v2.json` and, from this change, archives of
`odin-v` tags too, so a 0.12 Mac that can't reach GitHub gets Diri 2 there; it has to be deployed for
that (`updates-mirror/README.md`). Diri 2's own Sparkle feed has no mirror.

### First launch as diri

- **State.** Keep `~/.diri-odin`. Odin imports 1.0 read-only (projects, sessions, hosts, notes,
  settings) and never moves 1.0's folders, so going back to 1.0 finds them as they were, with
  one exception: schedules (see "Going back"). No rename: one folder per app is simpler than a migration that both apps must agree on.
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

### Going back

Settings, General (the bottom of the page), "Go back to Diri 1.0", in the build that replaced 1.0. If Odin won't open, the same
script in Terminal, from the app or downloaded from the release:

    sh /Applications/diri.app/Contents/Resources/go-back-to-diri-1.sh

It needs no password. It can be run again after any interruption, and finishes what it started.

What it does, in this order (`scripts/go-back-to-diri-1.sh`):

1. Makes sure there is a Diri 1.0 to go back to: `diri.app.diri-previous`, which Odin keeps for 7
   days, or the newest 1.0 (0.12 or later) from `appcast.json`, checked by checksum, signature, team
   and Gatekeeper. Until then Odin stays open and nothing has changed.
2. Closes Odin, drops an Odin update that waits for the quit, and stops Odin's daemon. Agents Odin
   started stop here. Agents that still run in 1.0's holders are not touched.
3. Has Odin write down its sessions (`--hand-back`). If Odin can't run, the list from its last clean
   stop is used, or an empty one.
4. Swaps the two apps by rename and opens 1.0. Odin ends up at `diri.app.diri-previous`, which 1.0
   deletes 20 seconds after it has started.

**What 1.0 gets.** Odin never edits 1.0's state. It leaves `~/.diri-odin/hand-back.json`, also each time
its daemon stops, and 1.0's Engine (0.12) takes it in once at its next start, before anything is
shown (`src/hand_back.odin`, `diri-engine/src/hand_back.rs` at the `v0.12.0` tag, `docs/diri1-updater.md`):

- A session started in Odin is listed in its folder, with its name, agent and conversation, and resumes
  there. Chats become terminal sessions with the same conversation.
- A 1.0 session that went on in Odin keeps its record. It resumes with the newer messages, because
  the conversation is the agent's own file, and with the newer conversation if that changed.
- Exactly the schedules Odin turned off in 1.0 are on again, from their next time. One the person had
  off stays off, and so does one they turned off in Odin.
- A session deleted in 1.0 after it came back stays deleted.

**One app at a time.** 1.0 takes nothing in while Odin's daemon runs, and the script doesn't put 1.0 in
place before that daemon is gone. Odin doesn't start a conversation that still runs in a 1.0 holder, it
shows that terminal.

**Coming to Odin again** is the same update. Sessions are matched by the ids the hand-back gave them, so
none shows twice. One that still runs in 1.0's holder is that same live terminal. One that went on in
1.0 continues with the newer messages. Schedules are taken again.

**What does not go over:** new notes and edits to notes made in Odin, browser panes, sessions on other
machines that were started in Odin, chats that never got a message, schedules made or edited in Odin.
They stay in `~/.diri-odin` and are there again in Odin. A session closed in Odin is still listed in 1.0.
A terminal agent other than Claude Code or Codex that was started in Odin is listed, but Odin does not
know its conversation, so 1.0 opens it without one.

**When Odin can't run at the time of going back:** sessions started since its last clean stop are missing
from 1.0's list. Their conversations are in the agents' own history (1.0: ⌘⇧H), and they are listed
after the next clean round trip. A schedule turned off in Odin since then is on again in 1.0.

**Withdrawing the pilot** stops new offers only. Someone already in Odin stays there until they go back.
A Mac that has downloaded the beta already installs it at the next quit, unless the channel is changed.

Odin's own Sparkle feed never offers a 1.0 build: versions only go up.

## Order of releases

### The pilot

1. **1.0 0.12 (universal), on `appcast.json`**, with `feat/diri2-beta-channel` in it. It creates the
   `updates` prerelease with `appcast-v2.json`, accepts links inside a bundle, has the channel, and takes
   sessions back. The friends must run it before anything else here matters.
2. `NOTARIZE=1 DIRI1_APP=<0.12's diri.app> scripts/package_cutover.sh 2.0.0`. It carries 0.12's `bin/`, so
   it has to be made after 0.12. Then `scripts/rehearse_cutover.sh dist/cutover-2.0.0`,
   `scripts/go_back_e2e.py <0.12's diri.app> dist/cutover-2.0.0`, and the list below by hand.
3. The publish commands the first script prints: the prerelease `odin-v2.0.0`, Odin's Sparkle feed, and
   last `appcast-diri2-beta.json`. That upload is the moment the channel offers it.
4. Tell the friends: Settings, General, Updates, Update channel, Diri 2 beta. And where
   `go-back-to-diri-1.sh` is, in case Odin won't open.
5. Later pilot builds reach people who are in Odin already through its own updates (`diri-appcast.xml`).
   Also add them to `appcast-diri2-beta.json`, for those who join later.

To withdraw: `appcast.py withdraw-beta`, then upload the file again. The script prints both commands.

### Everyone

1. Odin betas, `com.diri.odin`, stay on Odin's own Sparkle feed, side by side with 1.0.
2. Homebrew follows from the `vX.Y.Z` release the script prints (rule 4). The update mirror
   serves `odin-v` tags' zips once deployed with this change; before that, people who can't reach
   GitHub stay on 1.0.
3. `DIRI1_APP=<0.12's diri.app> scripts/release.sh <version> --notes <file>` (docs/releasing.md). It
   runs `NOTARIZE=1 scripts/package_cutover.sh <version> --everyone` in a clean checkout of
   origin/main and then the commands that script prints. The feed row is the last Mac step, and
   taking it out again withdraws the offer.
4. One release later, drop 1.0's `bin/` except the wake helper, once telemetry shows no 1.0 Engines.
   Done another way from 2026-12-13: 1.0's feeds stay on **2.0.4, the hop**, which carries all of
   `bin/`; Sparkle updates it to the newest. Ordinary releases use `package_cutover.sh <v> --odin`:
   a 16 MB build (44 before) with only the wake helper and a `dirijor` that says 1.0 was replaced
   (`scripts/diri1-dirijor-stub.sh`), no row in 1.0's feeds. Sparkle reaches only Odin installs,
   whose daemon has already stopped 1.0's Engine ("Running 1.0 agents"); running holders need no
   file on disk. `--everyone` makes a new hop, only when the build 1.0 installs must change (a
   fix to the import itself).

Done on 2026-12-12 up to step 3, with 2.0.1. The pilot's beta feed is withdrawn
(`appcast-diri2-beta.json` with no rows): 0.12 on that channel reads the stable feed too, so it gets
2.0.1 from the everyone row, Intel included.

### Who is moved, and how

| 1.0 install | What happens |
|---|---|
| macOS 0.12, Stable or Diri 2 beta | `appcast-v2.json` offers 2.0.1 (Apple silicon and Intel). One update. |
| macOS 0.12, Nightly | the nightly feed, plus `appcast-v2.json` for a newer major: 2.0.1. One update. |
| macOS 0.4.5 to 0.11.6, Stable | `appcast.json` offers 0.12.0, which then offers 2.0.1. Two updates, each at a quit. |
| macOS 0.10 to 0.11.6, Nightly | Before 0.12 this channel reads only the nightly feed, whose newest build is 0.10.2-nightly, so they were offered nothing newer. `appcast.py nightly-bridge` adds 0.12.0 to that feed (checked with 0.10.1's and 0.11.6's own feed code); then the row above. `check_release_channels.py` fails while the feed lacks it. |
| macOS with automatic checks off | only when they check by hand. |
| macOS, no route to GitHub | 0.12 falls back to the mirror for the feed and the archive; it needs the mirror deployed with `odin-v` archives. Older versions that know the mirror already get 0.12.0 through it. |
| macOS 0.4.1 and the Swift Dirijor app (0.2 to 0.4.0) | read a feed on the retired password-gated worker. Nothing reaches them; they download by hand. |
| Homebrew | see rule 4. |
| Linux, any version | 1.0 has no updater (`updates.rs` builds one only for macOS and Windows; Settings says to use the package) and never reads `linux-release.json`, so no file can move it. The `.deb` is the same package, `diri`: `sudo apt install ./diri_2.0.1_amd64.deb` (or `_arm64`) replaces 1.0. AppImage: download the new one. Diri 2 on Linux does not import 1.0's sessions (`~/.local/state/diri`), settings or notes; the agents' conversations stay in their own history. The only place 1.0 shows anything from GitHub is "Release notes" in What's New, which shows the body of the `latest` release (v0.12.0): editing that body is the one way to tell them in the app. Diri 2 then updates itself (`odin-release.json`, AppImage automatically, `.deb` with a download button). |
| Windows | no 1.0 release was published (CI artifacts were unsigned and cannot update themselves). Nobody to move. Even a crafted `appcast-windows-*.json` could not work: 1.0 requires an Authenticode signature from its own signer, and Diri 2's installer is unsigned. |

## Test plan

### One command

`scripts/rehearse_cutover.sh [<package folder>]` builds 1.0's own updater (Rust, so it needs
`cargo`) from the `v0.12.0` tag: `scripts/diri1_updater_src.sh` extracts that tag's `diri/` with
`git archive` into a temp folder once (`git fetch --tags` first if the tag is missing).
`DIRI_UPDATER_REF=<tag>` picks another 1.0 release, `DIRI_UPDATER_SRC=<checkout>` a checkout of
your own. `go_back_e2e.py` does the same. Both also need a signed 1.0 app (0.12 or later) from a
published release: this repository no longer builds 1.0. It works on copies in scratch folders with a scratch home, opens no window
and registers nothing. It checks:

- 1.0's real updater code, on a local feed: only the Diri 2 beta channel is offered Odin, only on the CPUs
  it was built for, and a build that is not notarized is refused for exactly that reason.
- The swap by 1.0's own helper script while a 1.0 program runs from the old bundle: same path and
  id, same signing requirement, entitlements, usage strings, links and documents, higher build
  number, `bin/` and the wake helper byte for byte, the old bundle kept.
- Odin's first launch, headless, on a made-up 1.0 home: sessions and projects come over, 1.0's
  files are byte-identical. Then the daemon: exactly one file changes, the schedules.
- A link's program runs once with its arguments as given and not again after a restart. The daemon
  moves from a beta to the new copy with its terminals.

`scripts/go_back_e2e.py <diri.app of 0.12> <package folder>` runs both apps' real programs offscreen in a
sandbox, with fake agents that notice when a conversation is open twice:

- `trip`: Stable and Nightly are offered nothing, the beta channel is. An update with agents running, work
  in Odin, back, every session resumed in 1.0, to Odin again, and back a second time. 1.0's data is
  compared before and after and every difference is named.
- `interrupted`: going back is killed at each of its six steps and run again.
- `broken`: Odin crashes at launch, hangs, or never ran.
- `download`: no 1.0 left on the disk, no connection, a damaged download, no room.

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
9. Go back with Settings, General, at the bottom of the page. macOS asks nothing, or only for App Management; say which. Steps 3 and 4
   hold, schedules are as before, sessions from Odin are there. Do the same once with the script in
   Terminal.
10. On an Intel Mac: the whole list, if the build is for both.
11. With a beta installed too: the beta quits, its agents keep running, then delete it.

## Owner decisions

1. Approve the flip: Odin 2.0.0 ships as `com.dirijor.diri`, named "diri".
2. Intel in the pilot: the build runs on Intel and the row says so by default, but nobody has used it on an
   Intel Mac. Either test one first, or package with `DIRI_ARCHS=arm64`.
3. Approve carrying 1.0's `bin/` (78 MB on disk) for one release so live agents survive.
4. Keep `~/.diri-odin` as Odin's state folder (no rename).
5. Keep 1.0's bundle for 7 days after the update (about 200 MB), rather than 20 seconds.
6. Before the general release, not the pilot: submit the Homebrew change (its rules want it reviewed and
   answered by a person).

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
