# Releasing Diri

Every release goes through one command, on the maintainer's Mac:

```sh
DIRI1_APP=<a published 1.0 0.12 diri.app> scripts/release.sh 2.0.5 --notes notes.md
```

`notes.md` is the release body on GitHub, which is also what Linux `.deb` and Windows zip users
read before updating. Write it with the changelog skill (`.claude/skills/changelog/SKILL.md`): one
or two lead items with a picture, a short list of other changes, then Fixes. The same skill cuts
the website's `website/whats-new-src/releases.json` entry from it.

It publishes the Mac half first and Linux and Windows when they are ready:

1. Checks before anything is published: `gh` is signed in, the notes file and the 1.0 app exist,
   the version is above the newest `odin-v` release, neither `odin-v2.0.5` nor `v2.0.5` exists, and
   the Odin checks (`linux`, `macos`, `windows` in `odin-platforms.yml`) passed on the commit being
   built. Pending checks are waited for; failed ones stop it unless `--allow-red`.
2. A clean worktree of origin/main at that fixed commit, in a temp folder (`DIRI_RELEASE_WORK`,
   default `$TMPDIR/diri-release-<version>`), never your checkout. The Mac starts to build and
   notarize there (`package_cutover.sh --odin`, see [cutover.md](cutover.md)) while pending checks
   finish; if they fail, the build is stopped and nothing is pushed. As soon as the app is built,
   Claude, Codex and Gemini each answer one short message in it (`scripts/agents_live_check.py`,
   through the accounts signed in on this Mac). One that doesn't answer stops the release the same
   way. `--skip-agent gemini` is for an outage at Google or a Mac that isn't signed in to it.
3. Once both pass, it pushes the `odin-v2.0.5` tag at that commit, so `odin-release.yml`
   builds Linux and Windows.
4. Mac, as soon as it is notarized: `scripts/check_update_offer.py` prints which versions will be
   offered this one, and stops if any would not. Then the `odin-v2.0.5` release, `diri-appcast.xml` on `odin-latest`
   (Diri 2 Macs), `appcast-v2.json` on `updates` (Diri 1.0 Macs), the `v2.0.5` release for Homebrew,
   then `check_release_channels.py`. If the workflow finished first, its draft gets the Mac files
   and is published instead.
5. Linux and Windows: it waits for the workflow, checks every file in `odin-release.json` against
   the release (size, SHA-256, URL) and `SHA256SUMS-linux-windows`, then uploads `odin-release.json`
   to `odin-latest`.
6. It prints what is live where and what `https://telemetry.diri.sh/latest` reports.

If the Linux or Windows build fails, the Mac release stays and `odin-release.json` is not
uploaded, so installed Linux and Windows copies stay on the previous version. It names the failed
jobs; fix them (or `gh run rerun <run> --failed`), then `scripts/release.sh 2.0.5 --desktop-only`.
If the Mac build fails after the tag is pushed, nothing is published (the workflow's release is a
draft); fix it and run again with `--resume`, which builds the tag's commit.

To try the real app before anyone is offered it, add `--hold`: it does everything up to the first
public step and stops. The notarized Mac app is in the work folder's `out`, the tag is pushed, and
Linux and Windows wait in a draft. `scripts/release.sh 2.0.5 --publish` then releases those same
files without building again. If the try finds a bug, delete the draft and the tag
(`gh release delete odin-v2.0.5 --cleanup-tag`), fix it and start over: nobody has seen the version,
except the Macs it was tried on, which need a higher build number (`DIRI_BUILD_NUMBER`).

`--dry-run` does every check and the Mac build (signed, not notarized; `SKIP_BUILD=1` skips it)
and prints each publishing command instead of running it. The log is `release.log` in the work
folder.

## Connectors

The WhatsApp, Telegram, iMessage and Obsidian helpers are not in the app: Diri downloads the one
somebody adds, for their system, from a release of its own (`connectors-1`, a prerelease that no feed
or page points at). `src/connectors_pins.odin` holds the size and SHA-256 of each file, and Diri runs
nothing else. When their Go sources change (`whatsapp/`, `telegram/`, `imessage/`, `obsidian/`):

1. `scripts/package_connectors.sh <next number>` builds, signs and notarizes them and writes the pins.
2. Publish them with the command it prints.
3. Merge the pins.

`release.sh` stops if the sources changed without this, or if a pinned file isn't online. Never
replace or delete the files of a released `connectors-N`: older copies of Diri still download them.

## Taking a release back

Done for 2.0.20 on 2026-12-27, the evening it went out: Google refused every Gemini chat in it.
With 2.0.5 the bad release and 2.0.4 the one before, in this order (the first line ends the offer):

```sh
R=cristicretu/diri; cd "$(mktemp -d)"
gh release download odin-latest --repo $R -p diri-appcast.xml -O bad.xml     # keep it for withdrawn.xml
# diri-appcast.xml here: bad.xml without 2.0.5's <item>, or the file 2.0.4 was released with
# ($TMPDIR/diri-release-2.0.4/out/diri-appcast.xml)
gh release upload odin-latest --repo $R --clobber diri-appcast.xml           # Mac updates
gh release download odin-v2.0.4 --repo $R -p odin-release.json
gh release upload odin-latest --repo $R --clobber odin-release.json          # Linux and Windows, if they had it
gh release edit odin-v2.0.4 --repo $R --latest                               # website, and Diri 1.0's feeds
gh release edit odin-v2.0.5 --repo $R --prerelease                           # keep its files
gh release delete v2.0.5 --repo $R --cleanup-tag                             # Homebrew's copy
```

Before moving "latest", check that `odin-v2.0.4` has `appcast.json` and `linux-release.json`. After,
run `scripts/check_release_channels.py` and look at `https://telemetry.diri.sh/latest`, and at the
version in Homebrew's cask.

Then add 2.0.5's `<item>` to `scripts/withdrawn.xml` and merge that. Updates never go back, so whoever
installed 2.0.5 stays on it until the next release, and the feed no longer says they exist. Without
the entry a release on the same day gets 2.0.5's build number, and those Macs are never offered it;
`release.sh` refuses to release until the entry is there.

Fix the cause and release the next version. Don't finish the bad one with `--desktop-only`
(`release.sh` refuses that too).

The rest of this page covers Linux and Windows, which GitHub Actions builds.

## Linux and Windows

| Platform | Files | Installs to |
|---|---|---|
| Linux x86_64 | `diri_<v>_amd64.deb`, `diri_<v>_x86_64.AppImage` | `/usr/lib/diri`, `/usr/bin/diri` |
| Linux aarch64 | `diri_<v>_arm64.deb`, `diri_<v>_aarch64.AppImage` | same |
| Windows x86_64 | `diri-<v>-windows-x86_64-setup.exe`, `diri-<v>-windows-x86_64.zip` | `%LOCALAPPDATA%\Programs\Diri\versions\<v>` |

Every package holds the app (`diri-odin`, which is also the daemon and the MCP server), the
remote host helpers for Linux x86_64 and aarch64 (`host/`), and the licence notices. There is no
macOS host helper in them: only a Mac can link it, so Linux and Windows copies can't open sessions
on a Mac over SSH. Both Linux packages ship the computer-use engine and its browser extension
in `usr/lib/diri/cua/`, along with static computer-use helpers for Linux x86_64 and aarch64
SSH hosts. Both Windows packages ship the Windows computer-use engine (`cua\diri-cua.exe`) and
its browser extension (`cua\browser-extension\`). The `.deb` recommends `python3-gi` and
`gir1.2-atspi-2.0` for accessibility and `tesseract-ocr` for text recognition. The AppImage uses
these tools from the system. The Linux packages are built on Ubuntu 22.04 and need glibc 2.35 or newer.

`.github/workflows/odin-release.yml` builds them on native runners, installs each one, opens it on
a virtual display and uninstalls it. Pull requests that touch packaging run it too; their packages
are the run's artifacts.

### Cutting a release by hand

`scripts/release.sh` does this; these are the steps it runs.

1. Tag the commit and push the tag: `git tag odin-v2.0.1 <sha> && git push origin odin-v2.0.1`.
   The version is the tag without `odin-v` (`2.0.1`, or `2.0.1-beta.3`).
2. The workflow builds everything and attaches it to the release of that tag:
   the six packages, `SHA256SUMS-linux-windows`, `odin-release.json`, and a Sigstore bundle
   (`<file>.sigstore.json`) for each Linux file and the checksum list. If the release exists (the
   Mac one was created first), it only adds files the release doesn't have. If not, it creates a
   **draft** prerelease; add the Mac files to it and publish it yourself. It never marks a release
   latest and never changes a feed.
3. Check the run, download a package or two, then publish the update to installed copies:

   ```sh
   gh release download odin-v2.0.1 --repo cristicretu/diri -p odin-release.json
   gh release upload odin-latest --repo cristicretu/diri --clobber odin-release.json
   ```

   Until this step, no installed copy sees the release. To take an update back, upload the previous
   release's `odin-release.json` the same way; copies that already downloaded the newer one still
   install it on their next restart.

Rerunning the workflow on the tag (`gh workflow run odin-release.yml --ref odin-v2.0.1`) fills in
files a failed run left out.

### How installed copies update

Release builds read `odin-release.json` from the `odin-latest` release 20 seconds after launch and
every 6 hours, and from Settings › General › Check for updates (the last row) (`src/updater_desktop.odin`).

Between those checks, release builds on every system ask `https://telemetry.diri.sh/latest` every
15 minutes (and when the app comes to the front, at most every 5) for the newest version
(`src/update_poll.odin`, `telemetry/worker/src/latest.ts`). When it is newer, the app runs its
normal check at once: Sparkle's background check on macOS, the check above elsewhere. So a release
reaches running copies within about 16 minutes of its feed going up (the Worker caches for one).
Without automatic update checks there are no requests; dev builds ask only with `DIRI_UPDATE_POLL=1`.

- **Mac**: Sparkle downloads, checks and stages the update in the background. From one of the last five
  releases it downloads a small update (about 2 MB from the release before, instead of 22 MB), which
  `scripts/make_deltas.sh` makes during packaging; `release.sh` uploads them with the zip and the feed
  names them. A copy that can't use one gets the whole zip. Sparkle only patches apps whose files
  everyone can read, so packaging sets those modes whatever the Mac's umask is; 2.0.17 and earlier
  were private to their owner, so the first release after them is a whole download. If the small
  updates fail, the release stops before anything is published; `DIRI_DELTAS=0` releases without them.
  The staged app is run once (`--handoff-caps`) while it waits, so macOS has scanned it before Restart.
- **AppImage**: downloads the new AppImage next to the running one, checks its size and SHA-256,
  and shows "Update ready". Restart to update renames it over the old file and opens it.
- **Windows installer**: downloads the new installer into `~\.diri-odin\updates`, checks it, and
  on Restart to update runs it silently. It waits for the app to quit, installs the new version in
  its own folder (the daemon may still be running from the old one), opens it, and removes older
  folders nothing runs from.
- **.deb and Windows zip**: Settings › General shows "Download 2.0.1" on its last row, which opens the release page.

A download that doesn't match the size and SHA-256 in the feed is deleted, and nothing is
installed. The feed may only point at this repository's release downloads. The trust in the feed
is HTTPS to github.com and write access to this repository.

The AppImage runs from a copy of itself in `~/.local/share/diri-odin/appimage/<build>/`, because
the daemon and its sessions outlive the window and the AppImage's mount does not. The newest three
copies are kept.

### Diri 1.0 on Linux and Windows

Diri 1.0 never shipped a Windows release, so there is no one to move.

1.0 on Linux has no in-app updater (it says to update with the package), so no feed reaches it.
People move by installing the new package:

- `.deb`: `sudo apt install ./diri_2.0.1_amd64.deb` upgrades the `diri` package in place.
  `diri` then opens Diri 2. 1.0's `dirijor` and `dirijor-mcp` commands are removed.
- AppImage: download the new one; 1.0's file can be deleted.

Diri 2 on Linux does not import 1.0's sessions, settings or schedules (that import is macOS only).
1.0's files in `~/.local/state/diri` and `~/.config/diri` stay where they are. Sessions running in
1.0 keep running until they end or the machine restarts, but Diri 2 doesn't show them. To go back:
`sudo apt install --allow-downgrades ./diri_0.12.0_amd64.deb` from the `v0.12.0` release.

### Windows code signing

Windows binaries (`diri-odin.exe` and the Inno Setup installer) are signed through
[SignPath.io](https://signpath.io) with a certificate from the
[SignPath Foundation](https://signpath.org):

1. Repository secret `SIGNPATH_API_TOKEN` holds the API token for the SignPath `CI builds` user.
2. Repository variable `DIRI_WINDOWS_SIGNING` controls signing:
   - `signpath-test`: signs non-tag CI builds using SignPath's self-signed `test-signing` policy
     (release tags remain unsigned until the production certificate is imported).
   - `signpath`: signs `odin-v*` tags using the production `release-signing` policy (requires manual
     approval in SignPath) and non-tag CI builds using `test-signing`.
3. SignPath artifact configurations `diri-app` and `diri-installer` enforce `ProductName=Diri` and
   `ProductVersion=<version>` on `diri-odin.exe` and `diri-<version>-windows-x86_64-setup.exe`.

With that enabled, a tag's run signs `diri-odin.exe`, builds the installer and zip from it, signs
the installer, and releases those instead of the unsigned ones.

### Checking a Linux download

```sh
sha256sum --ignore-missing -c SHA256SUMS-linux-windows
cosign verify-blob --bundle diri_2.0.1_amd64.deb.sigstore.json \
  --certificate-identity-regexp '^https://github\.com/cristicretu/diri/\.github/workflows/odin-release\.yml@refs/tags/odin-v' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  diri_2.0.1_amd64.deb
```

### Building one by hand

On Linux, from `diri-odin/`: `scripts/package_linux.sh 2.0.1` (needs the build tools listed in
`build_linux.sh`, plus zig, dpkg-dev, squashfs-tools and imagemagick). On Windows:
`scripts/package_windows.ps1 -Version 2.0.1 -HostDir <host helpers built on Linux>` (needs Inno
Setup 6). Both write to `dist/` and publish nothing.
