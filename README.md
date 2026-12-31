<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/hero-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/hero-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/hero.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/hero-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/hero-m.svg">
  <img align="top" src="docs/images/readme/hero.svg" alt="Every agent, fast. Seven coloured lines run down the page, draw the d of Diri's icon and carry on below the picture.">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/start.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/start-s.svg">
  <img align="left" src="docs/images/readme/start.svg" alt="">
</picture>

# Diri

The real Claude Code, Codex, Gemini and 18 other coding agents, on your own
accounts, in one native app. Free and open source.

[Website](https://diri.sh) · [Docs](https://diri.sh/docs/) · [Guides](https://diri.sh/guides/) · [What's new](https://diri.sh/whats-new/)

English · [日本語](README.ja.md) · [中文](README.zh-CN.md) · [한국어](README.ko.md)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/install-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/install-s.svg">
  <img align="left" src="docs/images/readme/install.svg" alt="">
</picture>
<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/install-out.svg#still">
  <img align="right" src="docs/images/readme/install-out.svg" alt="">
</picture>

## Install

[Mac](https://diri.sh), macOS 14 or newer

`brew install --cask diri`

[Linux](https://github.com/cristicretu/diri/releases/latest), AppImage or .deb

[NixOS](#build-it), x86_64: `nix run github:cristicretu/diri`

[Windows](https://github.com/cristicretu/diri/releases/latest), setup file

[iPhone beta](https://testflight.apple.com/join/82BeaW5c), iOS 17 or newer

[Quickstart](https://diri.sh/docs/quickstart/)

[Build it yourself](#build-it)

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/page-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/page-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/page.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/readme/page-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/page-m.svg">
  <img align="right" src="docs/images/readme/page.svg" alt="">
</picture>

Mac builds are for Apple silicon and Intel. Linux needs glibc 2.35 or newer, on
x86_64 or arm64. Windows is x86_64.

## One step, one page

A reply shows one step at a time, in one place: the file it reads, the edit, the
tests. The last page is the answer.

Native chats and real terminals sit side by side. Run Claude Code or Codex in
their own CLI whenever you want, or type `@Codex` in a chat for a second
opinion. Coming from T3 Code, Rex or herdr? Diri brings over your existing
chats and worktrees in one click.

Quit Diri or install a hot-swap update at any time. A background daemon keeps
your agents working, and if an agent crashes mid-turn, Diri resumes it on its
own.

<br clear="all">

<a href="https://diri.sh/docs/chats/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/pages-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/pages.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/pages-s.avif">
    <source type="image/avif" srcset="docs/images/readme/pages.avif">
    <img align="top" width="100%" src="docs/images/readme/pages.webp" alt="Diri on a Mac. Someone asks why an export times out. Claude reads two files, edits one, runs 42 tests and answers, each step in the same place.">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/team-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/team.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/team-s.svg">
  <img align="right" src="docs/images/readme/team.svg" alt="">
</picture>

## Agents start agents

One chat splits up a big job, waits for the others and
[checks their work](https://diri.sh/docs/mcp/). Their questions come to the chat
you're in.

<br clear="all">

<a href="https://diri.sh/guides/agent-teams/">
  <picture>
    <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/readme/family-s.webp">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/family.webp">
    <source type="image/avif" media="(max-width: 543px)" srcset="docs/images/readme/family-s.avif">
    <source type="image/avif" srcset="docs/images/readme/family.avif">
    <img align="top" width="100%" src="docs/images/readme/family.webp" alt="One chat has started four others, for search, sync, settings and import. Settings asks a question in the first chat, and it's answered there.">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/speed-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/speed.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/speed-s.svg">
  <img align="right" src="docs/images/readme/speed.svg" alt="">
</picture>

## Opens in 80 ms

A chat opens in 32 ms. A key is on the screen in 25 ms. Scrolling stays at 120
frames a second. [Measured](diri-odin/docs/bench.md) on an M4 Max with a 120 Hz
screen.

| Metric | Diri 2 (Odin + Metal) |
| --- | --- |
| Cold launch to first frame | 70–85 ms (~80 ms) |
| Open a chat (key to first frame) | 20–32 ms |
| Keystroke to screen (p95) | 25 ms |
| Scroll 2,000-message chat | 120 fps (8.33 ms/frame) |
| Memory at rest (1600×1000) | 114.5 MB GUI (138.0 MB with daemon) |
| Memory per extra thread | 0.73 MB |
| Idle CPU | 0.144% of one core |
| Ghost weight 25 s after quit | 0.00 MB |

Full methodology and ADEMark runs are in [`diri-odin/docs/bench.md`](diri-odin/docs/bench.md).

<br clear="all">

<a href="diri-odin/docs/bench.md">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/fast-s.svg">
    <img align="top" width="100%" src="docs/images/readme/fast.svg" alt="Diri opens in 80 ms, a chat opens in 32 ms, a key is on screen in 25 ms and a frame while scrolling takes 8.3 ms.">
  </picture>
</a>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/away-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/away.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/away-s.svg">
  <img align="right" src="docs/images/readme/away.svg" alt="">
</picture>

## Walk away

Your Mac keeps working. Approve a command, reply or start something new
[from your iPhone](https://diri.sh/docs/iphone/), over your own
[Tailscale](https://tailscale.com) network.

<br clear="all">

<a href="https://diri.sh/guides/iphone/">
  <picture>
    <source media="(max-width: 543px)" srcset="docs/images/readme/phone-s.webp">
    <img align="top" width="100%" src="docs/images/readme/phone.webp" alt="An iPhone with a question from Codex: which photos should dim in dark mode?">
  </picture>
</a>

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/more.svg#still">
  <img align="right" src="docs/images/readme/more.svg" alt="">
</picture>

## Also in Diri

- **[Run it later.](https://diri.sh/docs/scheduled-tasks/)** Type `every weekday at 9, check CI` and it becomes a schedule. Slack, GitHub, Linear, Sentry or Vercel can start an agent too. Diri can wake a sleeping Mac to run on time.
- **[Keep work apart.](https://diri.sh/docs/worktrees/)** Give a session its own Git worktree, then read the diff beside the chat. Diri removes the worktree when the work is merged.
- **[Use other apps.](https://diri.sh/docs/computer-use/)** Agents click and type in Mac apps in the background. Watch each step and scrub back through them.
- **See every session.** Pinch out, or press ⌥⌘-, for a canvas of every session by project. Zoom in and the tiles show live chats and terminals.
- **[Share a note.](https://diri.sh/docs/notes/)** Write the plan once. Agents read it and tick things off.
- **[Use another machine.](https://diri.sh/docs/remote-hosts/)** Run agents on a server over SSH, or move a running session there with its branch, uncommitted changes and conversation.
- **[Find anything.](https://diri.sh/docs/sessions/)** ⌘F searches a chat or a terminal's whole history. ⌘Y finds an old conversation.
- **[Quit any time.](https://diri.sh/docs/sessions/)** Closing or updating Diri doesn't stop your agents.

It works with [21 agents](https://diri.sh/agents/), including Cursor, Copilot,
OpenCode, Pi and Amp. Anything else runs in a terminal.

## Build it

- **App:** [`diri-odin/`](diri-odin/), in Odin and Metal. Run `./build.sh` there, `./build_linux.sh` on Linux or `./build_windows.ps1` on Windows.
- **Nix:** `nix build` builds the app on x86_64 Linux, and `nix develop` has the tools for `./build_linux.sh`. Outside NixOS the window needs [nixGL](https://github.com/nix-community/nixGL) to find the graphics driver.
- **iPhone app:** [`ios/`](ios/), in Swift. See its [build steps](ios/README.md#build).
- **Website:** [`website/`](website/). Run `npm run dev` there.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/sponsors.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/sponsors-s.svg">
  <img align="right" src="docs/images/readme/sponsors.svg" alt="">
</picture>

## Sponsors

<a href="https://browser302.com/?ref=diri" rel="sponsored"><img align="absmiddle" width="40" height="40" src="docs/images/readme/sponsors/browser302.svg" alt=""></a>&nbsp; <a href="https://browser302.com/?ref=diri" rel="sponsored"><b>Browser302</b></a>

Cloud browsers for AI agents.

<br clear="all">

<picture>
  <source media="(max-width: 1279px)" srcset="docs/images/readme/none.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/solo.svg#still">
  <img align="right" src="docs/images/readme/solo.svg" alt="">
</picture>

Diri is a solo project. I'm Cristian, and I build and maintain it, with help
from contributors. It's free, and sponsors help me keep working on it. If you
use Diri, or your company does, you can
[sponsor it](https://github.com/sponsors/cristicretu).

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/readme/end-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/readme/end.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/readme/end-s.svg">
  <img align="right" src="docs/images/readme/end.svg" alt="">
</picture>

## Take part

[Contribute](CONTRIBUTING.md)

[Report a bug](https://github.com/cristicretu/diri/issues/new?template=bug_report.yml)

[Discuss an idea](https://github.com/cristicretu/diri/discussions)

[Roadmap](ROADMAP.md)

[Privacy](PRIVACY.md)

[Security](SECURITY.md)

[License](LICENSE)

<br clear="all">

## Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

- **Committers and reviewers:** [@cristicretu](https://github.com/cristicretu)
- **Approvers:** [@cristicretu](https://github.com/cristicretu)
- **Privacy policy:** See [PRIVACY.md](PRIVACY.md).

Bug fixes, clearer docs and support for new agents are welcome.

Copyright 2026 Cristian Crețu and the Diri contributors. Licensed under [AGPL-3.0](LICENSE), with [notices](NOTICE).
