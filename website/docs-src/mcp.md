---
title: MCP server
description: What agents can do in Diri with its built-in tools, which agents get them, how sessions they start are grouped, and the docs server.
lead: Agents in Diri can open sessions, work with each other, write notes and set schedules. They get the tools for this from a server built into the app.
---
## Which agents have the tools

| Where | Agents |
| --- | --- |
| Chats on your Mac | All of them |
| Terminals on your Mac | Claude Code, Codex and OpenCode, when you start them from Diri’s buttons |
| Remote machines | None |

There is nothing to set up, and Diri doesn’t change your agents’ own settings files. An agent you start by typing its command in a plain terminal doesn’t get the tools.

## What to ask for

Use plain words. The agent picks the tools.

> Start a Codex session to fix the failing tests in storefront. Tell me when it’s done.

> Ask Gemini to check this plan, then fix what it finds.

> Open localhost:3000 beside this chat.

> Read my launch note and tick off what’s finished.

> Every weekday at 9, update the packages in tidepool and run the tests.

> When a pull request opens in field-notes, review it.

Agents can do these things:

- Open chats, terminals, browser pages and notes, up to 20 chats at once.
- Put a session beside another one, or run a chat on a connected machine.
- Make a worktree with Git and open a session in it. Ask for this when several agents will change the same files.
- Send a message to another session, wait for it to finish, and read its answer.
- Read, write and tick off [notes](/docs/notes/).
- Set up [schedules and events](/docs/scheduled-tasks/).

[MCP tools](/docs/mcp-tools/) lists every tool.

## Tools from other services

To give your agents the tools of another service, add its MCP server in **Settings › MCP servers**. A [plugin](/docs/plugins/) can bring servers too. They are in the same list, and you can turn each one off.

### iPhone and Android simulators

With [Peach](https://peachsim.com), an agent can make an app, run it on a simulated phone and tap through it to test it. You don't need Xcode or Android Studio.

1. In **Settings › MCP servers**, click **Add server** and choose **Peach**.
2. Sign in to Peach in the browser tab that opens.
3. In a new chat, ask for an app, or for one of the builds in your Peach account.

On a Mac the phone opens beside the chat, and you can use it while the agent works. On Linux and Windows the agent gives you a link to it. The simulator and the app's code are on Peach's servers, and its [plans](https://peachsim.com/docs/peach/plans) limit how long you can run one.

## Sessions that agents start

A session an agent opens sits under the agent’s own session in the sidebar, so you can see what belongs together. Open it to read along or send a message. You can also ask an agent to move a session under another one, or back to the top.

A session can report back to the one that started it, with its result or with what is blocking it. An agent can’t close the session it is running in.

Agents can read and message any of your sessions, not only the ones they started.

## Asking first

In **Ask first**, an agent asks before it uses one of these tools, as it does for anything else. In **Auto** and **Full access** it goes ahead.

Agents can’t see or enter the tokens for Slack, GitHub and other connected apps. You connect those yourself in **Settings › Events**, and replies an agent writes there wait for your OK unless you change that for the route.

## Docs MCP

These docs have a small read-only server of their own, separate from the tools above. With it an agent can search and read Diri’s documentation while it helps you. It needs no account and has three tools: `search_docs`, `read_doc` and `list_docs`.

Claude Code:

```sh
claude mcp add --transport http diri-docs https://diri.sh/mcp
```

Codex:

```toml ~/.codex/config.toml
[mcp_servers.diri-docs]
url = "https://diri.sh/mcp"
```

Every page is also plain Markdown. Add `.md` to its address, or point an agent at [llms.txt](/llms.txt).
