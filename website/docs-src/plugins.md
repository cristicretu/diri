---
title: Plugins
description: Add tabs, skills and MCP servers to Diri with plugins, see what each one can do before you allow it, and use the two that come with the app.
lead: A plugin can add a tab to Diri, and give your agents new skills and tools. You see what it can do before it runs.
---
## The two that come with Diri

- **Git graph** shows the project's branches and merges. Pick a commit, then click **Open changes** or press <kbd>Return</kbd>. Put it beside a chat and the agent knows which commit you are looking at.
- **Today's agenda** is a short list for the day. Type a task, or add a chat, a note or an event from another app with one click.

![A chat about the import screen beside Git graph, with two branches and a merge](shot:plugin-tab)

To open one, press <kbd>⌘</kbd><kbd>K</kbd> and type its name, or click it in **Settings › Plugins**. <kbd>⇧</kbd><kbd>Return</kbd> in <kbd>⌘</kbd><kbd>K</kbd> puts it beside the chat you are in. A plugin's tab is like any other: you can split it, move it and find it again after a restart. It shows the project it is in, or the project of the chat beside it.

## Add a plugin

1. Open **Settings › Plugins** and click **Add plugin**.
2. Type its place on GitHub, such as `acme/release-flow`, or the path of a folder on your computer.
3. Click **Review** to see what it can do.
4. Click **Allow**.

Nothing in it runs before step 4.

![What a plugin can do, with the riskier things marked, and the Allow button](shot:plugin-review)

| To add | Type |
| --- | --- |
| A public repository | `owner/repo` or its address |
| A folder inside a repository | `owner/repo:folder` |
| One version | `owner/repo@v1.2.0` |
| A folder on your computer | Its path |

An agent can add a plugin for you. Allowing it is left to you.

## Before you allow one

The review page lists what the plugin can do, in plain words. An orange mark means it could do real damage if its author wanted to: run programs, change files with Git, write to your agents, or give them instructions and tools.

**Worth checking** appears when something in the files deserves a second look, such as code that is hard to read or invisible characters. It doesn't prove that a plugin is harmful, and an empty list doesn't prove that it is safe.

**Ask an agent to check it** writes a question about the plugin in a new chat. Read it, then send it.

> [!WARNING]
> A program a plugin runs, and an MCP server that runs on your computer, can do anything you can. Allow those only from people you trust.

## Skills and MCP servers

While a plugin is on, its skills and MCP servers go to your agents in every project.

**Skills** are instructions for a certain task. Claude, Codex and Pi use one by themselves when it fits. To ask for one, type its name:

| Agent | What to type |
| --- | --- |
| Pi | `/skill:tag` |
| All others | `/release-flow:tag` |

They work in chats, and in terminals with Claude Code and Pi. Codex in a terminal and agents on [remote machines](/docs/remote-hosts/) don't get them yet.

**MCP servers** are listed in **Settings › MCP servers**, each with the name of its plugin. If one needs a key, open its menu and choose **Set API key** or **Set environment**. You can turn a server off there and keep the rest of the plugin.

## Update, turn off or remove

- **Update:** open the plugin's menu and choose **Look for an update**. You review the new version before it runs.
- **Turn off:** use its switch. Its tab stops, and agents lose its skills and servers. What it saved, and the sign-ins of its servers, stay for when you turn it on again.
- **Remove:** choose **Remove** in its menu. This also deletes what it saved. A folder of yours stays where it is.

If the files of an allowed plugin change on disk, it doesn't start until you have reviewed it again. A plugin you added from a folder is the exception: you are writing it, so it asks only when it wants to do more than before.

## When a plugin stops

A plugin can't slow Diri down. If its code runs for too long, uses too much memory or has a mistake, Diri ends it, and its tab says why. Click **Start again** to try once more.

| The tab says | What to do |
| --- | --- |
| It ran into an error | The line below says where. Tell its author, or look for an update. |
| It stopped responding | Start it again. If it keeps happening, tell its author. |
| It changed since you allowed it | Click **Review** and look at it again. |
| Diri was updated | Quit Diri and open it again. |

To make one yourself, see [Write a plugin](/docs/writing-plugins/).
