---
title: Diri documentation
nav: Introduction
description: How to install Diri, work with several coding agents side by side on your Mac, review what they change, and answer them from your iPhone.
lead: Everything you can do in Diri 2.0. If you would rather be shown, start with the [guides](/guides/).
---
Diri runs Claude Code, Codex, Gemini and other coding agents side by side on your Mac. You can talk to them in a chat or use their own terminal programs. The sidebar shows who is working, who is done and who needs you.

## Start here

| Page | What it covers |
| --- | --- |
| [Install](/docs/install/) | What you need, updates, and moving from Diri 1.0. |
| [Quickstart](/docs/quickstart/) | Your first session. |
| [Keyboard shortcuts](/docs/keyboard-shortcuts/) | All of them, grouped by task. |

## Every day

- [Chats](/docs/chats/): pick a model, answer questions, approve commands, tag another agent.
- [Terminals](/docs/terminals/): run an agent’s own program, or a plain shell.
- [Sessions](/docs/sessions/): the sidebar, splits, search and old conversations.
- [Changes and branches](/docs/worktrees/): see what an agent changed and undo what you don’t want.
- [Notes](/docs/notes/): plans and checklists your agents can read and edit.
- [Schedules and events](/docs/scheduled-tasks/): start an agent at a set time, or when something happens in another app.

## Away from the window

- [iPhone](/docs/iphone/): read, answer and approve from your phone.
- [Remote machines](/docs/remote-hosts/): run agents on any machine you reach over SSH.
- [Browser and computer use](/docs/computer-use/): let agents open web pages and use Mac apps.

## Reference

- [Supported agents](/docs/agents/), [MCP server](/docs/mcp/) and [MCP tools](/docs/mcp-tools/)
- [Accounts and usage](/docs/accounts/)
- [Security and privacy](/docs/security/)
- [Troubleshooting](/docs/troubleshooting/)

## On an Intel Mac, Linux or Windows

Diri 2.0 needs an Apple silicon Mac. Everything else runs Diri 1.0, which has [its own docs](/docs/1.0/).

## Read these docs from an agent

Add `.md` to any page’s address for its Markdown, for example [/docs/chats.md](/docs/chats.md). [llms.txt](/llms.txt) lists every page. To let an agent search the docs, add the [docs MCP server](/docs/mcp/#docs-mcp):

```sh
claude mcp add --transport http diri-docs https://diri.sh/mcp
```
