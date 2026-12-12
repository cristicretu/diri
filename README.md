<a href="https://diri.sh">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/images/readme/hero-light.webp">
    <img src="docs/images/readme/hero-dark.webp" width="1280" alt="Diri. Leave it running. The Mac app shows a chat with Claude beside the changes it made, and the same chat is open on an iPhone.">
  </picture>
</a>

# Diri

Diri runs Claude Code, Codex, Gemini and other coding agents side by side on
your Mac, and shows you which one needs you. It's free and open source. You use
the agents and accounts you already have.

[Website](https://diri.sh) · [Quickstart](https://diri.sh/docs/quickstart/) ·
[Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) ·
[What's new](https://diri.sh/whats-new/)

## Install

- **Mac** (macOS 14 or newer, Apple silicon or Intel): the DMG from [diri.sh](https://diri.sh), or from the newest `odin-v` release on [Releases](https://github.com/cristicretu/diri/releases). `brew install --cask diri` still installs 1.0, which then updates itself to 2.0.
- **Linux** (x86_64 or arm64, glibc 2.35 or newer) and **Windows** (x86_64): the AppImage, Debian package or setup file from the same release.
- **Diri 1.0** on a Mac updates itself to 2.0. On Linux it can't: install the 2.0 Debian package over it (`sudo apt install ./diri_<version>_amd64.deb`) or use the AppImage. See [Move from Diri 1.0](https://diri.sh/docs/install/#move-from-diri-1-0).
- **iPhone beta** (iOS 17 or newer): [TestFlight](https://testflight.apple.com/join/82BeaW5c)

The pictures and the list below show 2.0. Version 1.0 has [its own docs](https://diri.sh/docs/1.0/).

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

## Also in Diri

- **[Split up a big job.](https://diri.sh/docs/mcp/)** An agent can start other agents, wait for them and check their work.
- **[Keep work apart.](https://diri.sh/docs/worktrees/)** Give a session its own Git worktree, then read the diff beside the chat.
- **[Run it later.](https://diri.sh/docs/scheduled-tasks/)** Start an agent every weekday at 9, or when someone mentions it in Slack.
- **[Use other apps.](https://diri.sh/docs/computer-use/)** Agents can click and type in Mac apps in the background while you keep working.
- **[Share a note.](https://diri.sh/docs/notes/)** Write the plan once. Agents read it and tick things off.
- **[Use another machine.](https://diri.sh/docs/remote-hosts/)** Run agents on a server over SSH. They carry on while your Mac sleeps.
- **[Quit any time.](https://diri.sh/docs/sessions/)** Closing or updating Diri doesn't stop your agents.

It works with [21 agents](https://diri.sh/agents/), including Cursor, Copilot,
OpenCode, Pi and Amp. Anything else runs in a terminal.

## Build it

- **Diri 2.0:** [`diri-odin/`](diri-odin/), in Odin and Metal. Run `./build.sh` there (`./build_linux.sh` on Linux, `./build_windows.ps1` on Windows).
- **Diri 1.0:** the Rust app was removed after 0.12.0. Its source is at the [`v0.12.0`](https://github.com/cristicretu/diri/tree/v0.12.0) tag.
- **iPhone app:** [`ios/`](ios/), in Swift. See its [build steps](ios/README.md#build).
- **Website:** [`website/`](website/). Run `npm run dev` there.

Bug fixes, clearer docs and support for new agents are welcome. Start with the
[contributor guide](CONTRIBUTING.md).

[Report a bug](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml) ·
[Discuss an idea](https://github.com/cristicretu/diri/discussions) ·
[Roadmap](ROADMAP.md) · [Privacy](PRIVACY.md) · [Security](SECURITY.md)

Copyright 2026 Cristian Crețu and the Diri contributors. [AGPL-3.0](LICENSE), with [notices](NOTICE).
