<!-- Change the words here, then run: python3 docs/images/roadmap/draw.py. It redraws the lines and puts the pictures back. -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/first-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/first-m.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1359px)" srcset="docs/images/roadmap/first-l.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/first.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/first-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/first-m.svg">
  <source media="(max-width: 1359px)" srcset="docs/images/roadmap/first-l.svg">
  <img align="top" src="docs/images/roadmap/first.svg" alt="Not finished. Some of the seven lines in Diri's d are complete and run on down the page. The others stop partway round.">
</picture>

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/start-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/start-m.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/start.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/start-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/start-m.svg">
  <img align="left" src="docs/images/roadmap/start.svg" alt="">
</picture>

# Roadmap

Diri runs the agents you already use and adds only what they can't do alone.
They're good enough now that the bottleneck is you: how many you can keep track
of, and how much context you can hold. Everything below removes that bottleneck.

A line runs as far as the work has got. Where it comes loose, you can vote with
a thumbs-up on the issue, or say there that you want to build it.

This is direction, not a release calendar.

<br clear="all">

<!-- next -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/notes-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/notes.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/notes-s.svg">
  <img align="left" src="docs/images/roadmap/notes.svg" alt="">
</picture>

## Notes

Write a plan with to-dos.

Agents write notes back.

Send to-dos to agents. [Vote](https://github.com/cristicretu/diri/issues?q=%22Send+to-dos+to+agents%22)

You stay at the level of the plan while the agents do the work.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/windows-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/windows.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/windows-s.svg">
  <img align="left" src="docs/images/roadmap/windows.svg" alt="">
</picture>

## Windows

Runs on x86_64 PCs.

Installs with no warning. [Vote](https://github.com/cristicretu/diri/issues?q=%22Sign+the+Windows+build%22)

A native app, alongside macOS and Linux.

<br clear="all">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/bigger-swarms-s.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/bigger-swarms.svg#still">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/bigger-swarms-s.svg">
  <img align="left" src="docs/images/roadmap/bigger-swarms.svg" alt="">
</picture>

## Bigger swarms

Dozens of agents in parallel.

Every session on one canvas.

Agents steer agents. [Follow](https://github.com/cristicretu/diri/pull/1514)

Hundreds in parallel. [Vote](https://github.com/cristicretu/diri/issues?q=%22Hundreds+of+agents+in+parallel%22)

With status, review, and coordination that still fit in one head.

<br clear="all">

<!-- /next -->

<picture>
  <source media="(prefers-reduced-motion: reduce) and (max-width: 543px)" srcset="docs/images/roadmap/always-s.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1279px)" srcset="docs/images/roadmap/always-m.svg#still">
  <source media="(prefers-reduced-motion: reduce) and (max-width: 1359px)" srcset="docs/images/roadmap/always-l.svg#still">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/roadmap/always.svg#still">
  <source media="(max-width: 543px)" srcset="docs/images/roadmap/always-s.svg">
  <source media="(max-width: 1279px)" srcset="docs/images/roadmap/always-m.svg">
  <source media="(max-width: 1359px)" srcset="docs/images/roadmap/always-l.svg">
  <img align="top" src="docs/images/roadmap/always.svg" alt="Always. The lines that ran down the page run off its edge.">
</picture>

**Sessions never die.** Persistence and recovery that hold up under updates,
reconnects, crashes, and memory pressure.

**Every agent, done properly.** Launch, resume, and status detection for each
agent, tested against real terminal fixtures. Missing yours?
[Ask for it](https://github.com/cristicretu/diri/issues/new?template=agent_request.yml).

**Your machines.** Local or any SSH host you control, with no tmux, no sudo,
and no hosted relay.

**Releases you can trust.** Green CI, provenance and supply-chain checks,
signed and notarized builds, and Homebrew.

## Boundaries

No Diri account and no hosted relay for your sessions. Diagnostics are covered
by the [privacy notice](PRIVACY.md) and can be turned off. Agents run with your
user permissions. On a Mac you can run them in a sandbox instead.

## Something else

See [what people have asked for](https://github.com/cristicretu/diri/issues?q=is%3Aissue+is%3Aopen+sort%3Areactions-%2B1-desc),
most votes first. To propose something new, describe the workflow and the
smallest useful improvement in [Discussions](https://github.com/cristicretu/diri/discussions)
or a [feature request](https://github.com/cristicretu/diri/issues/new?template=feature_request.yml).
