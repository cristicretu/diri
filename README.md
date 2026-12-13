<a href="https://diri.sh">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/images/readme/hero-light.webp">
    <img src="docs/images/readme/hero-dark.webp" width="1280" alt="Diri. Leave it running. The Mac app shows a chat with Claude beside the changes it made, and the same chat is open on an iPhone.">
  </picture>
</a>

# Diri

Diri runs the real Claude Code, Codex, Gemini and 18 other coding agents side
by side on your Mac, Linux or Windows machine, and shows you which one needs
you. It's free and open source, and it uses the agents and accounts you already
have.

Agent apps make you pick: the real CLI in a bare terminal, or a nice window
with someone else's agent inside. We didn't want to pick. The CLIs are good and
get better every week, so Diri takes the wheel instead of reinventing it: one
fast window around them, a phone to answer from, and the few things they can't
do alone.

- **The real agents.** Your subscription, your CLI, no Diri account. When Claude Code ships something, you have it that day.
- **Native, and measured.** Odin and Metal. On a Mac it opens in 80 ms, puts a key on screen in about 25 ms and scrolls a 2,000-message chat at 120 fps. At rest it draws nothing. [Numbers and method.](diri-odin/docs/bench.md)
- **Fewer controls.** A schedule is a sentence, a second opinion is an `@`, a split is `⌘D`. If we can't make a feature simple, it stays out.
- **For everyone.** Chat or terminal, Mac, Linux, Windows and iPhone.

Not done yet: the iPhone app is a beta without notifications, agents can use other
apps only on a Mac, and the speed numbers are from a Mac.

[Website](https://diri.sh) · [Quickstart](https://diri.sh/docs/quickstart/) ·
[Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) ·
[What's new](https://diri.sh/whats-new/)

## Install

- **Mac** (macOS 14 or newer, Apple silicon or Intel): the DMG from [diri.sh](https://diri.sh), or from the newest `odin-v` release on [Releases](https://github.com/cristicretu/diri/releases). Or `brew install --cask diri`.
- **Linux** (x86_64 or arm64, glibc 2.35 or newer) and **Windows** (x86_64): the AppImage, Debian package or setup file from the same release.
- **iPhone beta** (iOS 17 or newer): [TestFlight](https://testflight.apple.com/join/82BeaW5c)

## Chats and real terminals

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/images/readme/split-light.webp">
  <img src="docs/images/readme/split-dark.webp" width="1280" alt="Claude Code fixing a Linux build in a terminal, beside a chat where Codex was tagged to review Claude's change.">
</picture>

Run Claude Code in a terminal the way you always have, or use Diri's own chat.
In a chat you can type `@Codex` to get a second opinion on what Claude did.

## Your agents on your iPhone

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/images/readme/answer-light.webp">
  <img src="docs/images/readme/answer-dark.webp" width="1280" alt="Answer from your iPhone. Two sessions on the Mac need you, and the phone asks whether Claude may run a database command.">
</picture>

Approve a command, reply, or start something new. The phone talks to your Mac
over your own [Tailscale](https://tailscale.com) network.

## See every session at once

Pinch out on a session, or press ⌥⌘-, and it shrinks into a tile on a canvas
of every session, grouped by project. Tiles that need you pulse at the edge.
Zoom in and the tiles show live chats and terminals. Pinch in or click
to go back into one.

## Also in Diri

- **[Run it later.](https://diri.sh/docs/scheduled-tasks/)** Type `every weekday at 9, check CI` and Diri saves it as a schedule. Agents can also start when something happens in Slack, GitHub, Linear, Sentry or Vercel. Diri can wake a sleeping Mac to run on time.
- **[Split up a big job.](https://diri.sh/docs/mcp/)** An agent can start other agents, wait for them and check their work.
- **[Keep work apart.](https://diri.sh/docs/worktrees/)** Give a session its own Git worktree, then read the diff beside the chat. Diri removes the worktree when the work is merged.
- **[Use other apps.](https://diri.sh/docs/computer-use/)** Agents click and type in Mac apps in the background. Watch each step beside the chat and scrub back through them.
- **[Share a note.](https://diri.sh/docs/notes/)** Write the plan once. Agents read it and tick things off.
- **[Use another machine.](https://diri.sh/docs/remote-hosts/)** Run agents on a server over SSH, or move a running session there with its branch, uncommitted changes and conversation.
- **[Find anything.](https://diri.sh/docs/sessions/)** ⌘F searches a chat or a terminal's whole history. ⌘Y finds an old conversation.
- **[Quit any time.](https://diri.sh/docs/sessions/)** Closing or updating Diri doesn't stop your agents.

It works with [21 agents](https://diri.sh/agents/), including Cursor, Copilot,
OpenCode, Pi and Amp. Anything else runs in a terminal.

## Build it

- **App:** [`diri-odin/`](diri-odin/), in Odin and Metal. Run `./build.sh` there (`./build_linux.sh` on Linux, `./build_windows.ps1` on Windows).
- **iPhone app:** [`ios/`](ios/), in Swift. See its [build steps](ios/README.md#build).
- **Website:** [`website/`](website/). Run `npm run dev` there.

Bug fixes, clearer docs and support for new agents are welcome. Start with the
[contributor guide](CONTRIBUTING.md).

[Report a bug](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml) ·
[Discuss an idea](https://github.com/cristicretu/diri/discussions) ·
[Roadmap](ROADMAP.md) · [Privacy](PRIVACY.md) · [Security](SECURITY.md)

Copyright 2026 Cristian Crețu and the Diri contributors. [AGPL-3.0](LICENSE), with [notices](NOTICE).
