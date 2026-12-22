---
title: Quickstart
description: Open Diri for the first time, and have an agent working in one of your projects a few minutes later.
---
You need Diri [installed](/docs/install/) and at least one agent on your Mac, such as Claude Code or Codex. Diri runs the agents you already have, with the accounts they are signed in to. [Agents](/docs/agents/) lists them and how to get one.

## The first launch

The first time you open Diri, it draws its logo, then opens straight onto a new session. While it does, it brings over your work: sessions from Diri 1.0, past conversations from Claude Code, Codex and Pi, chats from T3 Code, and panes from herdr and Rex. Diri only reads them. Nothing changes in the other apps. If this Mac already has Diri 1.0 sessions, Diri skips the logo and opens with your 1.0 sessions and settings.

A line at the bottom of that first page says what came over:

- Click a source's name to take it back out of the sidebar, and again to bring it back.
- **Restore from backup…** opens a Diri backup and restores it after you confirm.
- Hover a color to preview it on the whole window, and click one to keep it.

The line goes away once you open a session. After that, Diri shows one hint at a time above the bottom of the sidebar, when it becomes useful: after your first answer, how to ask another agent with **@**. Click a hint to try it, or **×** to never see it again. You can turn hints off in Settings › General. Settings has everything else, such as layout, language and [letting agents use your Mac](/docs/computer-use/). To see the logo again, choose **Help › Welcome to Diri**.

## Coming from T3 Code

Your T3 Code chats open in Diri as chats, each in its project and its worktree. The ones you were using are in the sidebar. The ones you had settled or archived, or hadn't touched for two weeks, are in **Session history** (<kbd>⌘</kbd><kbd>Y</kbd>).

- **Go on where you were.** Write in a chat and its agent picks up the same session. If that session is no longer on your Mac, or its worktree is gone, the agent starts from the chat's recent messages instead.
- **Keep both open.** While an agent is working on a chat in T3 Code, Diri says so. A message you send waits, and goes when that turn ends.
- **After you write in Diri,** the chat stays in Diri. What you add to it in T3 Code no longer shows here.

If you already use Diri, turn on **Chats from T3 Code** in Settings › General. Turning it off takes the chats back out, except the ones you wrote in. Keyboard shortcuts, themes and accounts don't come over.

## Start a session

![The new session page for storefront, with a task typed in the message box](shot:new-chat)

1. Press <kbd>⌘</kbd><kbd>T</kbd>, or click **New** in the sidebar.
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

The word beside the model, such as **Auto**, sets what the agent does without asking. Click it to change it. New chats start in **Auto**, where Claude and Codex ask only before risky actions. Other agents run everything in **Auto**, so choose **Ask first** for Gemini if you want to approve edits and commands.

When an agent wants approval, a card appears above the box. Press <kbd>Return</kbd> to allow it once or <kbd>Esc</kbd> to deny it. See [Chats](/docs/chats/).

## Check what it did

Click the button at the top right of the window, **Branch, changes and links**, to see the branch and open the changed files. Then reply in the same chat with anything you want fixed.

## Use the agent's own terminal

To run Claude Code, Codex or another agent the way it runs in a terminal, click its name below the box on the new session view. **Terminal** in the row below opens a plain shell. See [Terminals](/docs/terminals/).

> [!TIP]
> If a chat says you need to sign in, open that agent in a terminal once, follow its own sign-in steps, then send your message again.

## Close the window

You can quit Diri while agents work. They carry on, and the sessions are there when you open it again. [Sessions](/docs/sessions/) covers finding, snoozing and closing them.
