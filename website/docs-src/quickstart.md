---
title: Quickstart
description: Open Diri for the first time, go through the welcome screens, and have an agent working in one of your projects a few minutes later.
---
You need Diri [installed](/docs/install/) and at least one agent on your Mac, such as Claude Code or Codex. Diri runs the agents you already have, with the accounts they are signed in to. [Agents](/docs/agents/) lists them and how to get one.

## The welcome screens

The first time you open Diri, it walks you through ten short screens. **Continue** and **Back** move between them, and **Done** at the top right finishes from anywhere. If this Mac already has Diri 1.0 sessions, Diri skips the welcome and uses your 1.0 settings.

1. **Bring your work over.** Tick what to import: sessions from Diri 1.0, past conversations from Claude Code, Codex and Pi, and panes from herdr. Diri only reads them. Nothing changes in the other apps.
2. **Look.** Pick a theme or make your own, and choose light, dark or automatic.
3. **Layout and language.** Put the sidebar on the left or right, set the spacing, and choose English, Español or 中文.
4. **Chats or terminals.** Choose what a new session opens as.
5. **Let agents use your Mac.** Click **Set up** if you want agents to click and type in other apps, or **Not now**. See [Browser and computer use](/docs/computer-use/).

The next four screens are short demos: tagging a second agent, one agent starting others, starting agents on events, and running on another machine. The last one lists a few shortcuts.

You can change all of this later in Settings. To see the screens again, choose **Help › Welcome to Diri**.

## Start a session

![The new session page for storefront, with a task typed in the message box](shot:new-chat)

1. Press <kbd>⌘</kbd><kbd>T</kbd>, or click **New** in the sidebar. If you chose terminals in the welcome, use **New** for this one.
2. Click the project name above the headline and choose a folder. **Choose folder...** adds one that isn't listed.
3. If the folder is a git repository, choose **Local** to work in the folder itself, or **New worktree** to give the agent its own copy on a new branch. [Changes and branches](/docs/worktrees/) explains both.
4. Click the model's name in the box to choose another model and how hard it should think. The logos beside it are your other agents.
5. Type a task and press <kbd>Return</kbd>.

A good first task is small and easy to check:

```text
Read this project and tell me how to run it. Then add a "Getting started"
section to the README with the exact commands, and try them yourself.
```

The session appears in the sidebar under its project, and the agent's steps and reply appear in the chat.

## Decide how much it may do

The word beside the model, such as **Auto**, sets what the agent does without asking. Click it to change it. New chats start in **Auto**, where Claude asks only before risky actions. Other agents run everything in **Auto**, so choose **Ask first** for Codex or Gemini if you want to approve edits and commands.

When an agent wants approval, a card appears above the box. Press <kbd>Return</kbd> to allow it once or <kbd>Esc</kbd> to deny it. See [Chats](/docs/chats/).

## Check what it did

Click the button at the top right of the window, **Branch, changes and links**, to see the branch and open the changed files. Then reply in the same chat with anything you want fixed.

## Use the agent's own terminal

To run Claude Code, Codex or another agent the way it runs in a terminal, click its name below the box on the new session view. **Terminal** in the row below opens a plain shell. See [Terminals](/docs/terminals/).

> [!TIP]
> If a chat says you need to sign in, open that agent in a terminal once, follow its own sign-in steps, then send your message again.

## Close the window

You can quit Diri while agents work. They carry on, and the sessions are there when you open it again. [Sessions](/docs/sessions/) covers finding, snoozing and closing them.
