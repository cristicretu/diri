---
title: Install Diri
nav: Install
description: Install Diri on a Mac, Linux or Windows, keep it up to date, move over from Diri 1.0, or remove it and everything it saved.
lead: Diri runs on macOS 14 or newer (Apple silicon and Intel), Linux on x86_64 or arm64, and Windows on x86_64.
---

## Install

On a Mac:

1. Download the newest 2.x version from the [releases page](https://github.com/cristicretu/diri/releases).
2. Open the download and move **diri** to your Applications folder.
3. Open it.

On Linux, download the AppImage or the Debian package for your machine from the same page. The Linux packages need glibc 2.35 or newer, as on Ubuntu 22.04. On Windows, download the setup file and run it.

Diri runs agents you already have, such as Claude Code and Codex. Install at least one and sign in to it. [Agents](/docs/agents/) lists the ones Diri knows.

## Update

Diri checks for updates every few hours and downloads them in the background. When one is ready, **Update ready** appears at the bottom of the sidebar.

- **Restart** installs it now. Your sessions keep running while Diri restarts.
- **Later** hides the message. The update installs when you quit.

To check yourself, open Settings, then **About**, and click **Check for updates**. The same page shows your version.

The Debian package and the Windows ZIP don't update themselves. When a new version is out, **About** shows a button that opens its download page.

## Move from Diri 1.0

On a Mac, Diri 1.0 updates itself to 2.0. It has to be on version 0.12 or newer first, so install any update it offers.

Agents that are running in 1.0 keep running through the update. They appear as terminals in the sidebar. When one ends, it continues in a new terminal.

> [!NOTE]
> An agent that was running during the update can't use Diri's own tools until you restart it.

### What comes with you

| From 1.0 | In 2.0 |
| --- | --- |
| Sessions | Each one becomes a terminal in the sidebar, with its name, pin and split. Archived sessions move to **Settled**. |
| Projects | Every project with a session, and every pinned one, in the same order. |
| Notes | All of them, with their pictures. |
| Schedules | All except those started by a change in a folder. The copies in 1.0 are turned off so nothing runs twice. |
| Hosts and accounts | Ready to use, with the same sign-ins. |
| Paired iPhones | They connect to 2.0 once 1.0 has quit. |
| Preferences | Language, notifications, sounds, terminal theme and text size, and your choice about sharing usage. |

If you have a very large number of old sessions, the newest come first. Diri tells you how many didn't fit.

### What doesn't

- Custom shortcuts, including the global one
- Launch recipes, and your default agent and host
- Terminal font and cursor settings, horizontal tabs and window looks
- Named workspaces and unread marks
- Output from sessions that had already ended
- Computer use. Set it up again in Settings, under **General**.

Amp, Cline, Devin, Grok, Kiro and Maki can't reopen an old conversation, so their sessions start a new one and say so.

### Go back to 1.0

Diri keeps the old app for a week.

1. Quit Diri.
2. In Applications, rename `diri.app` to something else.
3. Rename `diri.app.diri-previous` to `diri.app` and open it.
4. Turn your schedules on again.

Your 1.0 sessions and notes are still there. Anything you started in 2.0 stays in 2.0. Version 1.0 will offer the update again unless you turn off **Update automatically** in its settings.

After the first week, download 1.0 from the releases page and replace the app.

### On Linux

Diri 1.0 on Linux can't update itself, so it won't tell you about 2.0. Install 2.0 yourself:

- Debian package: download it for your machine and run `sudo apt install ./diri_<version>_amd64.deb` (`_arm64.deb` on arm64). It replaces 1.0, and `diri` opens 2.0.
- AppImage: download the new one and delete the old.

Diri 2.0 doesn't bring over 1.0's sessions, settings or schedules on Linux, and 1.0's files stay where they are. Agents running in 1.0 keep running until they end, but 2.0 doesn't show them. Their conversations are still in each agent's own history.

## Remove Diri

1. Close the sessions you don't need. Agents keep running after you quit the app, so stop them first.
2. Quit Diri and delete **diri** from Applications.
3. Restart your Mac, so that nothing of Diri is left running.
4. To delete its data too, go to your home folder in Finder, press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>.</kbd> to show hidden files, and delete `.diri-odin`.

> [!WARNING]
> That folder holds your notes and the worktrees Diri made. Commit and push any work in those worktrees before you delete it.

If you came from 1.0, its data is in `~/Library/Application Support/Dirijor`. Your project folders are not touched, and neither are the conversations your agents keep themselves.
