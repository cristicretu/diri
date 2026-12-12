# Getting started

This page describes Diri 1.0, whose source is at the `v0.12.0` tag. For Diri 2, see
[diri.sh/docs](https://diri.sh/docs/).

## Install

On macOS 15 or newer, install the signed and notarized universal build:

```sh
brew install --cask diri
```

Alternatively, download the latest DMG from [GitHub Releases](https://github.com/cristicretu/diri/releases/latest),
open it, and drag Diri to Applications. The app checks the same release feed for
updates; it never installs one until you click restart.

On x86_64 or arm64 Ubuntu 22.04 or 24.04, use an AppImage or Debian package from a
[GitHub release](https://github.com/cristicretu/diri/releases) that includes Linux
artifacts, or build from source. Linux packages are not included in every
release. The [Linux beta guide](https://github.com/cristicretu/diri/blob/v0.12.0/diri/LINUX.md) covers installation, source
builds, and current platform limits.

## Your first session

1. Open Diri and add a project directory.
2. Create a session and choose Claude Code, Codex, another supported agent, or a
   plain shell.
3. Work in the embedded terminal. The sidebar summarizes whether each agent is
   working, waiting for input, or done.
4. Quit and reopen Diri. The background daemon owns the PTY, so the session and
   its terminal history remain available.

Claude Code and Codex have first-class status detection and resume support.
Other agents may offer partial detection; every agent can still run as a normal
terminal.

Install each agent's CLI separately. For local agents, Diri checks your login
shell's PATH and common package-manager locations, including pnpm's global
executables in both `PNPM_HOME` and `PNPM_HOME/bin` (pnpm 11). After installing
an agent while Diri is open, use **Settings → Agents → Refresh**. For a custom
location that still isn't detected, use **Add…** on that agent's row to select
its executable.

## Drag and drop in the sidebar

Drag a session up or down to reorder it among its siblings: the row lifts and
follows the pointer while its neighbours slide out of the way, and releasing
keeps the new order. Drop it on another project's header, or beside one of its
rows, to move the session (and the sessions it started) into that project; the
agent keeps its working directory. Holding a drag near the top or bottom of
the list scrolls it. Drag a session out to the zone that appears below the last
project to move it to your home folder. Project headers reorder the
same way. Escape cancels a drag and puts everything back, and releasing where
nothing accepts the drop does nothing.

## Sidebar usage indicator

Choose **Settings → Appearance → Window → Sidebar usage indicator**:
**Estimated cost** (default) keeps today's estimated API cost, **Hidden** removes
only the metric, and **Remaining quota** shows the lowest remaining percentage
across all quota windows of the currently selected local Claude and Codex logins
(not every saved account or the accounts of running sessions). Hover the percentage
to identify its agent, account, and quota window.

Quota mode shows **—** if any current login has missing data, a fetch error, a
window whose reset has passed, or data more than six minutes old. Open the account
menu to refresh. While **Remaining quota** is selected, Diri also refreshes the
current logins' limits every few minutes so the percentage stays current; the
other modes only refresh when you open the account menu.

## Working from the keyboard

⌘N opens the launcher, ⌘T starts a session with the default agent, ⌘K is the
command palette, and ⌃⇥ switches between running sessions. ⌘P goes straight to
the palette’s project page; ⇧⌘H searches past chats. In the palette, choose
Settings → Color theme to preview themes with the arrow keys and save with Enter. The
[keyboard shortcuts reference](KEYBOARD_SHORTCUTS.md) lists every binding grouped
by task, and explains which surface wins when two of them want the same key.

## Parallel work with worktrees

Create separate sessions with separate git worktrees when agents may edit the
same repository. This keeps branches and working trees isolated while Diri
gives you one place to monitor them. Treat each worktree as a normal checkout:
commit or move changes before deleting it.

## Agent orchestration

Diri ships a CLI and MCP server. A running agent can create or inspect Diri
sessions when you explicitly configure the MCP server. That capability is
powerful: it can launch local processes with your user privileges. Only expose
it to agents you trust and review requested actions.

## Remote hosts

Remote sessions connect directly over SSH; Diri does not run a hosted relay.
On first use, Diri probes the host and installs a verified matching Helper in
the remote user's private cache. Each session gets an independent PTY Holder,
so the remote host needs neither `tmux` nor a preinstalled Diri service.

Diri reports whether the host can keep user processes alive after logout. Use
a dedicated non-admin account when possible, and avoid forwarding credentials
the remote job does not need. The [remote architecture](https://github.com/cristicretu/diri/blob/v0.12.0/diri/REMOTE_PORT.md)
documents the transport and persistence model. The
[remote-node guide](https://github.com/cristicretu/diri/blob/v0.12.0/diri/NODE.md) covers the optional enhanced mode for VPS
accounts, fleet usage, and transactional handoff.

## Diagnostics

Run this when the CLI is available:

```sh
dirijor doctor
```

Daemon logs and session state live under
`~/Library/Application Support/Dirijor`. Logs may contain terminal output,
paths, or secrets printed by a process, so redact them before filing an issue.
See [SUPPORT.md](../SUPPORT.md) for the details to include.

## Local data and uninstalling

After stopping Diri and its daemon, remove the app and these directories if you
also want to remove its local state:

```text
~/Library/Application Support/Dirijor
~/Library/Application Support/diri
~/Library/Caches/diri/updates
```

Read [PRIVACY.md](../PRIVACY.md) and the [security model](SECURITY-MODEL.md)
before using Diri with sensitive repositories or remote hosts.
