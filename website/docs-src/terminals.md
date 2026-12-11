---
title: Terminals
description: Run Claude Code, Codex or any other program in a real terminal inside Diri, read its status in the sidebar, and know what survives a restart.
---
## Open one

| To open | Do this |
| --- | --- |
| A shell in the current project | Press <kbd>⌘</kbd><kbd>J</kbd> |
| Claude Code, Codex or another agent | Click its name below the box on the new session view |
| Either one in a certain project | Hover the project in the sidebar and click **+** |
| An agent by name | Press <kbd>⌘</kbd><kbd>K</kbd>, type the agent's name and choose the one marked **(terminal)** |

Hold <kbd>⇧</kbd> while you click a name on the new session view to open it in a split.

If you mostly work in terminals, set **New sessions** to **Terminal** in Settings › General. <kbd>⌘</kbd><kbd>T</kbd> then opens a shell.

![Claude Code in a terminal in Diri, after fixing a build](shot:terminal)

## Agents in a terminal

Agents run as their own program, with the same keys, menus and settings as in any other terminal. Their own commands, such as `/model` in Claude Code, work as usual.

Diri reads what the agent is doing and shows it in the sidebar: working, waiting for you, or finished. You also get a notification when it stops or needs an answer. This works too when you type `claude` or `codex` yourself at a shell prompt.

When you leave the agent, you land in a shell in the same folder, with the output still above. The tab doesn't close.

## Plain shells

A shell's row is named after the program running in it, such as `npm run dev`. At the prompt it shows the folder. If a command runs for more than a few seconds and finishes while you are elsewhere, its row gets a dot.

Type `exit` to end the shell and close its tab. If a shell stops with an error, the tab stays open so you can read it, with **Restart** and **Close** below.

## Links, copying and pasting

- Hold <kbd>⌘</kbd> and click a link to open it.
- Drag to select, double-click for a word, triple-click for a line. Then press <kbd>⌘</kbd><kbd>C</kbd>.
- If the program uses the mouse itself, hold <kbd>⇧</kbd> while you drag.
- Drop a file on the terminal, or paste one, to insert its path. A pasted screenshot becomes a file path as well, so an agent can open it.
- <kbd>⇧</kbd><kbd>Return</kbd> starts a new line in Claude Code and Codex without sending.
- <kbd>⌘</kbd><kbd>⌫</kbd> clears the line you are typing.

Programs can copy to your Mac's clipboard, also from a machine you reached over SSH. Each terminal keeps about 2,000 lines to scroll back through.

## What keeps running

| When | Shells and their programs | Agents |
| --- | --- | --- |
| You switch to another session | Keep running | Keep running |
| You quit or update Diri | Keep running | Keep running |
| Your Mac restarts | The screen and folder come back with a new shell. Programs need starting again | The screen comes back, and the conversation continues when you open the tab |
| You close the session | Ends | Ends |

After a Mac restart, a faint line marks where the old output stops. If an agent hadn't saved a conversation yet, it starts fresh in the same folder.

If you close a terminal by mistake, press <kbd>⇧</kbd><kbd>⌘</kbd><kbd>T</kbd>. It comes back while Diri is still open.

> [!NOTE]
> An agent conversation can only run in one place. If another app already has it open, Diri shows it for reading only.

## On another machine

Once you add a host, you can open terminals there. They keep running on that machine when your Mac sleeps or goes offline, and Diri reconnects by itself. See [Remote machines](/docs/remote-hosts/).

## Chat or terminal

The same agent works in both. A [chat](/docs/chats/) gives you approval cards, tagging, waiting messages and revert. A terminal gives you the agent's own screen and every command it has. You can keep one of each side by side: press <kbd>⌘</kbd><kbd>D</kbd> to split the window.
