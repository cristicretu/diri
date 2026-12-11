---
title: Diri vs cmux
description: cmux is a free, scriptable Ghostty-based Mac terminal for agents. Diri adds chats, agent status, worktrees and agents that start other agents, and they outlive the app.
competitor: cmux
checked: 2026-10-01
---
cmux is a free, open-source macOS terminal built on libghostty, with vertical tabs, split panes, a scriptable browser, notification rings when an agent needs you, and a CLI and socket API for everything. Diri is a free, open-source native app built around coding agents: chats and terminals side by side, with live status, optional git worktrees, notes, and tools that let agents start and talk to other agents. Both are native Mac apps that run agents in real terminals. cmux is a general terminal first, and Diri is an agent app first.

## At a glance
| | Diri | cmux |
| --- | --- | --- |
| Platforms | Mac with Apple silicon, macOS 14 or newer; iPhone app in TestFlight beta. Intel Macs and Linux use Diri 1.0 | macOS only for now; iOS app in TestFlight beta |
| Price | Free | Free; a Founder's Edition offers early access features |
| License | AGPL-3.0 | GPL-3.0-or-later for the client; server components under BSL 1.1 |
| Built with | Its own native interface, drawn with Metal | Swift and AppKit on libghostty |
| Agents | Chats with Claude, Codex, Gemini, Cursor, Copilot, OpenCode and others; 20 agents recognised in terminals, plus any command | Any agent that runs in a terminal |
| Status and attention | Working, done and needs you for each session, in the sidebar and as notifications | Notification rings and unread badges, triggered by OSC 9/99/777, the CLI or agent hooks |
| Isolation | Optional git worktree per session | Not documented |
| Review | Changes beside the chat for the last turn, uncommitted work or the whole branch, with line comments that go to the agent; pull request and check status. No commit or merge buttons | Sidebar shows git branch and PR status; no diff panel documented |
| Remote hosts | Any machine you reach over SSH, with no tmux or sudo | `cmux ssh` workspaces, with browser panes routed through the remote network; can attach to remote tmux sessions |
| Agents controlling agents | Built-in tools: open sessions, message them, wait for them, read their answers, split panes, write notes, set schedules | CLI and socket API: create workspaces, split panes, send input, read screens; Claude Code teammates as native splits |
| Session persistence | Agents keep running when you quit the app | Restores layout, directories and best-effort scrollback on relaunch; does not keep live processes, supported agents can resume via hooks |
| Notes and planning | Notes and checklists that agents can read and edit | Not documented |

## Where Diri is different

### Agents keep running when you quit
Quit Diri and every agent keeps working. Open it again and each session is where you left it. cmux restores your layout and scrollback on relaunch, and resumes supported agents from saved session ids, but says it does not checkpoint live processes. See [Sessions](/docs/sessions/).

### Chats as well as terminals
You can run Claude Code in a terminal as usual, or talk to Claude, Codex, Gemini and others in Diri's own chat, where you pick the model, approve commands and tag a second agent for another opinion. See [Chats](/docs/chats/) and [Supported agents](/docs/agents/).

### Worktrees and changes beside the chat
Any session can have its own git worktree. The diff opens next to it, and a comment on a line goes back to the agent. In a chat you can also undo the files an agent changed after a message. See [Changes and branches](/docs/worktrees/).

### Agents that work together
cmux's socket API drives terminals: panes, keystrokes, screen reads. Diri's tools work with sessions. An agent opens helpers, waits for them, reads their final answers and can be told when one is stuck. See [MCP server](/docs/mcp/).

### Remote without tmux
Diri runs agents on any machine you reach over SSH and needs no `tmux` there. See [Remote hosts](/docs/remote-hosts/).

## Where cmux is a better fit
- **A general-purpose terminal.** If you want one terminal for everything, with agents as one use among many, cmux is a full Ghostty-based terminal with vertical and horizontal tabs and splits.
- **A scriptable browser next to the terminal.** cmux splits a real browser pane beside your shell and lets scripts navigate, snapshot the DOM, click, type and evaluate JavaScript. Diri has a browser pane too, but agents can only open pages in it. They do their clicking in a separate browser or in your own.
- **Agent-agnostic by design.** cmux needs no per-agent support: anything that prints a standard notification escape sequence lights up. Diri recognises 20 agents, so a brand-new one runs as a plain terminal without agent status until Diri adds it.
- **Fits a tmux workflow.** If you already keep work in tmux on remote boxes, cmux can attach to those sessions directly.

## Switching
Diri runs the same agents with your existing logins, and nothing in your repositories changes.
- Install Diri and open a folder: [Quickstart](/docs/quickstart/).
- Check which of your agents work as chats and which run in a terminal: [Supported agents](/docs/agents/).
- Connect the hosts you use with `cmux ssh` in **Settings › Hosts**: [Remote hosts](/docs/remote-hosts/).
- Diri has no command-line tool. Scripts written against cmux's socket have no direct replacement, but agents inside Diri can open and steer sessions with the [MCP tools](/docs/mcp-tools/).
- Agent pages: [Claude Code](/agents/claude-code/), [Codex](/agents/codex/), [Gemini](/agents/antigravity/), [OpenCode](/agents/opencode/).

## Sources
- [cmux homepage](https://cmux.com/) — checked 2026-10-01
- [cmux on GitHub](https://github.com/manaflow-ai/cmux) — checked 2026-10-01
- [cmux README](https://github.com/manaflow-ai/cmux/blob/main/README.md) — checked 2026-10-01
