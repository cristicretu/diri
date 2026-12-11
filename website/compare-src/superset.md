---
title: Diri vs Superset
description: Both run many coding agents in parallel. Superset adds a hosted MCP, an SDK and paid remote access. Diri is a native Mac app, AGPL-3.0, and uses plain SSH.
competitor: Superset
checked: 2026-10-01
---
Superset is a desktop workspace for running many coding agents in parallel, each in its own git worktree, with a diff viewer, in-app browser, CLI, SDK, hosted MCP server and paid remote access and automations. Diri covers much of the same ground as a native Mac app: chats and terminals side by side with live status, optional worktrees, a browser pane, schedules, and tools that let agents start and work with other agents. The biggest differences are license, how remote machines are reached, and what each charges for.

## At a glance
| | Diri | Superset |
| --- | --- | --- |
| Platforms | Mac with Apple silicon, macOS 14 or newer; iPhone app in TestFlight beta. Intel Macs and Linux use Diri 1.0 | macOS (Apple silicon or Intel), experimental Linux x64 AppImage, iPhone app with Pro; no Windows |
| Price | Free | Free tier; Pro $20/mo, or $15 per user per month billed yearly; Enterprise custom |
| License | AGPL-3.0, open source | Elastic License 2.0, source-available (not OSI-approved) |
| App stack | Its own native interface, drawn with Metal | Electron and React |
| Agents | Chats with Claude, Codex, Gemini, Cursor, Copilot, OpenCode and others; 20 agents recognised in terminals, plus any command | 21 listed agents; says any CLI agent works without configuration; built-in chat pane too |
| Isolation | Optional git worktree per session | A git worktree for every workspace |
| Review | Changes beside the chat for the last turn, uncommitted work or the whole branch, with line comments that go to the agent; pull request and check status. No commit or merge buttons | Diff viewer to stage, commit, push and open PRs |
| Remote hosts | Any machine you reach over SSH, with no tmux or sudo | Remote access through the Superset Relay on Pro; the host runs Superset and must stay awake |
| Agents controlling agents | Built-in tools: open sessions, message them, wait for them, read their answers, split panes, write notes, set schedules | Hosted MCP server with OAuth: create workspaces, launch agent sessions, tasks, automations |
| Session persistence | Agents keep running when you quit the app | Sessions survive app restarts with output and scrollback |
| Notes and planning | Notes and checklists that agents can read and edit | Tasks through its MCP and CLI; Linear integration on Pro |
| Scheduling | Schedules run with the app closed, catch up after sleep and can wake the Mac; events from other apps can start agents too | Automations on Pro |

## Where Diri is different

### Plain SSH for remote work
Diri reaches a machine the way you already do, with your SSH configuration and keys. It needs no `tmux` or `sudo` there, there is no relay in between, and it is free. See [Remote hosts](/docs/remote-hosts/).

### Agents that work together, without an account
Diri's tools for agents are part of the app, and every chat agent gets them. An agent can open helpers, wait for them and read their answers, and none of it goes through a hosted service. See [MCP server](/docs/mcp/) and [Security](/docs/security/).

### Native, and open source
Diri is a native Mac app licensed AGPL-3.0, which allows any use including commercial use, as long as modified versions, including hosted ones, publish their source under the same license. Superset's ELv2 lets you fork and self-host for your team but not offer it as a service.

### Several accounts
Diri can keep several Claude Code or Codex logins, switch every session to another one, and move on by itself when one reaches its usage limit. See [Accounts and usage](/docs/accounts/).

### Events, for free
A Slack mention, a GitHub pull request, a Linear issue or a Sentry error can start an agent on your Mac, and so can a time of day. See [Schedules and events](/docs/scheduled-tasks/).

## Where Superset is a better fit
- **More around the terminal.** Setup and teardown scripts per workspace, a CLI and a TypeScript SDK. Diri has none of those. Both have a chat and an in-app browser that finds your running servers.
- **Worktree per task by default.** Every Superset workspace is its own worktree, and you can push and open a PR from the diff viewer. In Diri worktrees are opt-in, and you commit and open PRs in a terminal, on GitHub or by asking an agent.
- **Automations and team features.** Pro adds automations, Linear and Slack integrations, and unlimited users, with SSO and audit logs on Enterprise. Diri's [schedules and events](/docs/scheduled-tasks/) run on your own Mac, so it has to be awake, and Diri has no team features.
- **Reach your workspaces from anywhere.** The relay lets you open a workspace on another machine without setting up SSH or a VPN. Diri reaches other machines over SSH, and its iPhone app reaches your Mac over Tailscale.

## Switching
Both apps run the agents you already have, on your own subscriptions, so the agents and their logins carry over unchanged.
- Install Diri and open your repository: [Quickstart](/docs/quickstart/).
- Superset workspaces are git worktrees. Open their folders in Diri, or start new sessions with **New worktree**: [Changes and branches](/docs/worktrees/).
- Press <kbd>⌘</kbd><kbd>Y</kbd> to find Claude Code and Codex conversations already on your Mac and continue them in Diri.
- For a remote machine, connect it in **Settings › Hosts** with the same `ssh` destination you use today.
- Agent pages: [Claude Code](/agents/claude-code/), [Codex](/agents/codex/), [OpenCode](/agents/opencode/), [Gemini](/agents/antigravity/), [Amp](/agents/amp/).

## Sources
- [Superset homepage](https://superset.sh/) — checked 2026-10-01
- [Superset pricing](https://superset.sh/pricing) — checked 2026-10-01
- [Superset on GitHub](https://github.com/superset-sh/superset) — checked 2026-10-01
- [Superset docs: overview](https://docs.superset.sh/) — checked 2026-10-01
- [Superset docs: install](https://docs.superset.sh/install) — checked 2026-10-01
- [Superset docs: the Superset model](https://docs.superset.sh/superset-model) — checked 2026-10-01
- [Superset docs: agent integration](https://docs.superset.sh/agent-integration) — checked 2026-10-01
- [Superset docs: remote access](https://docs.superset.sh/remote-access) — checked 2026-10-01
- [Superset docs: MCP server](https://docs.superset.sh/mcp-server) — checked 2026-10-01
