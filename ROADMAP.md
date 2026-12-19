<!-- Change the words here, then run: python3 docs/images/roadmap/draw.py. It redraws the lines and puts the pictures back. -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/start.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/start-s.svg">
  <img align="left" src="docs/images/roadmap/start.svg" alt="">
</picture>

# Roadmap

Diri runs the agents you already use and adds only what they can't do alone.
They're good enough now that the bottleneck is you: how many you can keep track
of, and how much context you can hold. Everything below removes that bottleneck.

This is direction, not a release calendar. Solid lines have shipped.
Dotted ones haven't been started: vote for one, or offer to build it.

<br clear="all">

<!-- next -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/notes-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/notes.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/notes-s.svg">
  <img align="left" src="docs/images/roadmap/notes.svg" alt="">
</picture>

## Notes

Write a plan with to-dos.

Agents write notes back.

Send to-dos to agents. [Vote](https://github.com/cristicretu/diri/issues?q=%22Send+to-dos+to+agents%22)

You stay at the level of the plan while the agents do the work.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/windows-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/windows.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/windows-s.svg">
  <img align="left" src="docs/images/roadmap/windows.svg" alt="">
</picture>

## Windows

Runs on x86_64 PCs.

Installs with no warning. [Vote](https://github.com/cristicretu/diri/issues?q=%22Sign+the+Windows+build%22)

A native app, alongside macOS and Linux.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/bigger-swarms-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/bigger-swarms.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/bigger-swarms-s.svg">
  <img align="left" src="docs/images/roadmap/bigger-swarms.svg" alt="">
</picture>

## Bigger swarms

Dozens of agents in parallel.

Every session on one canvas.

Agents steer agents. [Follow](https://github.com/cristicretu/diri/pull/1514)

Hundreds in parallel. [Vote](https://github.com/cristicretu/diri/issues?q=%22Hundreds+of+agents+in+parallel%22)

With status, review, and coordination that still fit in one head.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/projects-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/projects.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/projects-s.svg">
  <img align="left" src="docs/images/roadmap/projects.svg" alt="">
</picture>

## Projects

Chats in their own worktree.

Worktrees ready to run. [Vote](https://github.com/cristicretu/diri/issues?q=%22Worktrees+ready+to+run%22)

More than one repo. [Vote](https://github.com/cristicretu/diri/issues?q=%22Several+repos+in+one+project%22)

For work that spans repos, with nothing to set up first.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/side-questions-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/side-questions.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/side-questions-s.svg">
  <img align="left" src="docs/images/roadmap/side-questions.svg" alt="">
</picture>

## Side questions

Fork a chat at any message.

Ask without forking. [Vote](https://github.com/cristicretu/diri/issues?q=%22Ask+a+side+question%22)

Ask about the work without adding to the chat it came from.

<br clear="all">

<!-- /next -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/always-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/always.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/always-s.svg">
  <img align="left" src="docs/images/roadmap/always.svg" alt="">
</picture>

## Always

**Sessions never die.** Persistence and recovery that hold up under updates,
reconnects, crashes, and memory pressure.

**Every agent, done properly.** Launch, resume, and status detection for each
agent, tested against real terminal fixtures. Missing yours?
[Ask for it](https://github.com/cristicretu/diri/issues/new?template=agent_request.yml).

**Your machines.** Local or any SSH host you control, with no tmux, no sudo,
and no hosted relay.

**Releases you can trust.** Green CI, provenance and supply-chain checks,
signed and notarized builds, and Homebrew.

<br clear="all">

## Boundaries

No Diri account and no hosted relay for your sessions. Diagnostics are covered
by the [privacy notice](PRIVACY.md) and can be turned off. Agents run with your
user permissions. On a Mac you can run them in a sandbox instead.

## Something else

See [what people have asked for](https://github.com/cristicretu/diri/issues?q=is%3Aissue+is%3Aopen+sort%3Areactions-%2B1-desc),
most votes first. To propose something new, describe the workflow and the
smallest useful improvement in [Discussions](https://github.com/cristicretu/diri/discussions)
or a [feature request](https://github.com/cristicretu/diri/issues/new?template=feature_request.yml).
