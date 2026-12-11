---
title: Diri vs Conductor
description: Conductor runs four agents behind a Mac chat interface with a PR flow and paid cloud workspaces. Diri has chats and terminals for many more, free and open source.
competitor: Conductor
checked: 2026-10-01
---
Conductor is a Mac app for running Claude Code, Codex, Cursor and OpenCode in parallel, each in its own workspace built on a git worktree, with a chat composer, diff viewer, pull request flow and optional cloud workspaces on paid plans. Diri is a free, open-source native Mac app that runs coding agents as chats or in real terminals, side by side, shows which ones need you, and lets agents start and work with other agents.

## At a glance
| | Diri | Conductor |
| --- | --- | --- |
| Platforms | Mac with Apple silicon, macOS 14 or newer; iPhone app in TestFlight beta. Intel Macs and Linux use Diri 1.0 | Mac; a mobile app is listed on the Pro plan |
| Price | Free | Free plan; Pro $50/mo; Teams $60/mo per user (invite-only); Enterprise custom |
| License | AGPL-3.0, open source | Not documented on its site |
| Agents | Chats with Claude, Codex, Gemini, Cursor, Copilot, OpenCode and others; 20 agents recognised in terminals, plus any command | Claude Code, Codex, Cursor and OpenCode |
| How agents appear | A chat with model picker, reasoning and permission modes, or the agent's own terminal interface | A chat composer with model picker and modes, plus a terminal for ad hoc commands |
| Isolation | Optional git worktree per session, chosen when you start it | A git worktree and branch for every workspace, created by default |
| Review | Changes beside the chat for the last turn, uncommitted work or the whole branch, with line comments that go to the agent; pull request and check status. No commit or merge buttons | Diff viewer with comments, agent review, create PR, Checks tab for CI and review threads, merge |
| Remote hosts | Your own machines over SSH, with no tmux or sudo | Conductor Cloud workspaces on Pro and above, running on Conductor-managed infrastructure |
| Agents controlling agents | Built-in tools: open sessions, message them, wait for them, read their answers, split panes, write notes, set schedules | Conductor API and hosted MCP server (beta) that manage cloud workspaces |
| Session persistence | Agents keep running when you quit the app | Archived workspaces restore with chat history; behavior on app quit not documented |
| Notes and planning | Notes and checklists that agents can read and edit; plan mode | A per-workspace `.context` folder for notes and handoffs; plan mode |
| Scheduling | Schedules run with the app closed, catch up after sleep and can wake the Mac; events from Slack, GitHub, Linear, Sentry and others can start agents too | Routines, listed in its changelog |
| Account | No Diri account; bring your own agents and logins | Bring your own subscriptions and keys; its hosted MCP server uses a Conductor sign-in |

## Where Diri is different

### Chats and real terminals
You can use Diri's chat, or run the agent in a terminal with its own interface, where every slash command and prompt works as its authors intended. Besides the four agents Conductor runs, Diri chats with Gemini, Copilot, Amp, Grok, Droid and others, and recognises Aider, Cline and Pi in terminals. See [Supported agents](/docs/agents/).

### Agents outlive the window
Quit Diri and agents keep working. Open it again and the sessions are where you left them. See [Sessions](/docs/sessions/).

### Remote on your own machines
Diri runs agents on any machine you reach with `ssh`. It needs no `tmux` or `sudo` there, and your code stays on hardware you control. See [Remote hosts](/docs/remote-hosts/).

### Agents that run other agents, locally
Every chat agent in Diri gets tools to open sessions, wait for them and read what they found. The new sessions sit under the one that started them in the sidebar. It is part of the free app and needs no account. See [MCP server](/docs/mcp/).

### Agents that use your Mac
Agents can use web pages and Mac apps in the background while you keep working. See [Browser and computer use](/docs/computer-use/).

## Where Conductor is a better fit
- **A guided, opinionated workflow.** Every workspace gets a worktree and branch by default, and the path from issue to pull request to merge is built in: create a workspace from a branch, PR, GitHub issue or Linear issue, review in the diff viewer, open the PR, and watch CI and review threads in the Checks tab. In Diri, worktrees are opt-in, and you commit, open and merge PRs on GitHub, in a terminal or by asking an agent.
- **Cloud workspaces and collaboration.** Pro adds Conductor Cloud workspaces, multiplayer with live collaboration, an API and a mobile app. Diri has no hosted compute and no multi-user features.

## Switching
Diri runs the same agents with the same logins you already use, so there is nothing to migrate for the agents themselves.
- Install Diri and point it at your repository: [Quickstart](/docs/quickstart/).
- Your existing worktrees are ordinary git checkouts. Open their folders in Diri, or start new sessions with **New worktree**: [Changes and branches](/docs/worktrees/).
- Press <kbd>⌘</kbd><kbd>Y</kbd> to find Claude Code and Codex conversations already on your Mac, including ones started elsewhere, and continue them in Diri.
- Agent pages: [Claude Code](/agents/claude-code/), [Codex](/agents/codex/), [Cursor](/agents/cursor/), [OpenCode](/agents/opencode/).

## Sources
- [Conductor homepage](https://www.conductor.build/) — checked 2026-10-01
- [Conductor pricing](https://www.conductor.build/pricing) — checked 2026-10-01
- [Conductor docs: introduction](https://www.conductor.build/docs/) — checked 2026-10-01
- [Conductor docs: isolated workspaces](https://www.conductor.build/docs/concepts/workspaces-and-branches) — checked 2026-10-01
- [Conductor docs: workflow](https://www.conductor.build/docs/concepts/workflow) — checked 2026-10-01
- [Conductor docs: agent modes](https://www.conductor.build/docs/concepts/agent-modes) — checked 2026-10-01
- [Conductor docs: checks](https://www.conductor.build/docs/reference/checks) — checked 2026-10-01
- [Conductor docs: API](https://www.conductor.build/docs/api) — checked 2026-10-01
- [Conductor docs: MCP server](https://www.conductor.build/docs/api/mcp) — checked 2026-10-01
- [Conductor docs: privacy](https://www.conductor.build/docs/reference/privacy) — checked 2026-10-01
- [Conductor changelog](https://www.conductor.build/changelog) — checked 2026-10-01
