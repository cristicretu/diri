---
title: Diri vs herdr
description: herdr is a cross-platform terminal multiplexer for agents with a socket API. Diri is a native Mac app with chats, notes, schedules and agents that start other agents.
competitor: herdr
checked: 2026-10-01
---
herdr is an open-source terminal multiplexer for coding agents: one Rust binary with a TUI, a background server that keeps agent terminals alive when you detach, status detection for over 20 agent CLIs, SSH machines in the same window, plugins, and a socket API agents can drive. Diri is an open-source native Mac app with the same core idea, agents that keep running and tell you when they need you, plus its own chats, notes, schedules, account switching and tools for agents to work together. Both are open source (Diri AGPL-3.0, herdr Apache-2.0). The main split is a terminal interface versus a Mac app.

## At a glance
| | Diri | herdr |
| --- | --- | --- |
| Interface | Native Mac app with chats and terminals | TUI in any terminal, keyboard and mouse |
| Platforms | Mac with Apple silicon, macOS 14 or newer; iPhone app in TestFlight beta. Intel Macs and Linux use Diri 1.0 | macOS, Linux, Windows |
| License | AGPL-3.0 | Apache-2.0 |
| Agents | Chats with Claude, Codex, Gemini, Cursor, Copilot, OpenCode and others; 20 agents recognised in terminals, plus any command | Over 20 agent CLIs detected by screen manifests, plus agents that self-report their state |
| Status | Working, done and needs you, read from each chat or terminal | Screen reading, replaced by integration reports where available; working, blocked, idle |
| Isolation | Optional git worktree per session | Worktree methods in the socket API open checkouts as workspaces |
| Review | Changes beside the chat for the last turn, uncommitted work or the whole branch, with line comments that go to the agent; pull request and check status. No commit or merge buttons | Not documented |
| Remote hosts | Any machine you reach over SSH, with no tmux or sudo | SSH; herdr package and background server on the remote, installable during setup |
| Agents controlling agents | Built-in tools: open sessions, message them, wait for them, read their answers, split panes, write notes, set schedules | CLI and socket API: start, prompt and wait on agents, split panes, subscribe to events; agent skill files |
| Persistence | Agents keep running when you quit the app | Processes survive detach; after a server restart, layout returns and supported agents resume, other processes do not |
| Extensibility | Events from Slack, GitHub, Linear, Sentry, Vercel, webhooks, folders and commands can start agents; no plugins | Agent manifests, plugins and a marketplace |
| Notes and planning | Notes and checklists that agents can read and edit | Not documented |

## Where Diri is different

### Chats as well as terminals
herdr runs agents in terminal panes. Diri does that too, and also has its own chat for Claude, Codex, Gemini and others, where you pick the model, approve commands and tag a second agent. See [Chats](/docs/chats/).

### See what changed
The diff opens beside the session, for the last turn, uncommitted work or the whole branch. A comment on a line goes back to the agent, and in a chat you can undo the files an agent changed after a message. See [Changes and branches](/docs/worktrees/).

### Agents that work together
herdr's API can prompt an agent and wait until it is blocked or idle. Diri's tools open sessions, wait for them and return each one's final answer, and a helper can report back when it is done or stuck. See [MCP server](/docs/mcp/).

### A Mac app for the rest of the work
Diri has notes your agents can edit, a browser beside the chat, [schedules and events](/docs/scheduled-tasks/) that start agents, an iPhone app for answering them, several Claude Code and Codex accounts, and an estimate of what you spend. See [Accounts and usage](/docs/accounts/).

## Where herdr is a better fit
- **Windows, and anywhere a terminal runs.** herdr runs on macOS, Linux and Windows and lives inside the terminal you already use. Diri 2.0 needs a Mac with Apple silicon.
- **Multiplexer model.** If you think in tmux-style sessions, panes and tabs with detach and reattach, herdr gives you that model with agent awareness on top.
- **Plugins.** herdr has executable workflow plugins with event hooks and a marketplace to share them. Diri has no plugins.
- **Broader agent detection.** herdr's list includes agents Diri does not recognise in a terminal, such as Qwen Code and Letta Code, and supports agents that report their own state.

## Switching
Diri runs the same agents on the same logins, so they carry over unchanged. Your herdr worktrees are ordinary git checkouts you can open as folders in Diri.
- Install Diri: [Quickstart](/docs/quickstart/).
- Bring your herdr sessions over: press <kbd>⌘</kbd><kbd>K</kbd>, choose **Import projects** and keep **herdr** selected. Diri adds the panes herdr saved as sessions in the same folders. It only reads herdr's files and never changes them.
- Connect the SSH machines you use with herdr in **Settings › Hosts**: [Remote hosts](/docs/remote-hosts/).
- Diri has no command-line tool. Automation that agents run maps to the [MCP tools](/docs/mcp-tools/).
- Agent pages: [Claude Code](/agents/claude-code/), [Codex](/agents/codex/), [Cursor](/agents/cursor/), [OpenCode](/agents/opencode/), [Amp](/agents/amp/).

## Sources
- [herdr homepage](https://herdr.dev/) — checked 2026-10-01
- [herdr on GitHub](https://github.com/ogulcancelik/herdr) — checked 2026-10-01
- [herdr docs](https://herdr.dev/docs) — checked 2026-10-01
- [herdr docs: agents](https://herdr.dev/docs/agents/) — checked 2026-10-01
- [herdr docs: session state](https://herdr.dev/docs/session-state/) — checked 2026-10-01
- [herdr docs: connecting machines](https://herdr.dev/docs/connecting-machines/) — checked 2026-10-01
- [herdr docs: socket API](https://herdr.dev/docs/socket-api/) — checked 2026-10-01
