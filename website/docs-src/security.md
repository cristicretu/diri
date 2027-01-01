---
title: Privacy and security
nav: Security
description: What Diri sends from your Mac and what stays there, how to turn off usage and crash reports, and how to control what agents can do.
lead: Your sessions, notes and code stay on your Mac. Diri sends a daily usage count and crash reports, and you can turn both off.
---

## What leaves your Mac

| What | Where it goes |
| --- | --- |
| Your prompts and the code an agent reads | The agent's own provider, under your account with them. Diri doesn't see them in between. |
| Usage counts and crash reports | Diri's server, unless you turn them off. |
| Update checks, and a list of model prices used to work out cost | Downloaded from GitHub. |
| Pictures linked in a chat or note, and pages you open in the browser | Loaded from the site they are on. |
| Events and replies for Slack, GitHub or Linear | Straight to that service, if you connect it. |

Dictation uses Apple's speech recognition. It runs on your Mac when macOS supports that for your language. Otherwise Apple's servers do the work.

## Usage and crash reports

At most once a day, Diri sends:

- a random number for this install, and your login name on this computer
- which days you used Diri and how often it was opened
- how many chats and terminals were started, and with which agents
- how many messages you sent in chats, and how many turns agents in terminals finished
- whether you used splits, worktrees, changes, notes, schedules or your iPhone that day
- how many times something failed, and which kind of failure: signed out, agent not installed, usage limit, no connection, message not sent, worktree not made, or another error
- how long Diri took to open, and how long the first word of a reply took, as rough ranges
- the version of Diri and of macOS or Linux, and the type of processor

After a crash or a freeze, it sends which part of Diri's own code was running, the version, and which kind of screen was open, such as a chat or a note.

Neither includes prompts, output, code, the text of errors, file paths, or the names of projects and machines.

To turn both off, open Settings, then **General**, and switch off **Share usage and crash reports**. Anything that was waiting to be sent is not sent later either.

## What agents can do

An agent runs as you, with your files and your network. You choose how much it does before asking, next to the message box.

| Access | What happens |
| --- | --- |
| **Auto** | Asks only before risky actions. Works with Claude and Codex. With Gemini and other agents it falls back to Ask first. |
| **Ask first** | Asks before edits and commands. Works with Claude, Codex and Gemini. |
| **Full access** | Runs everything without asking. |
| **Plan** | Reads and plans, changes nothing. |

When an agent asks, you can refuse, allow it once, or always allow that kind of action in this project. A request nobody answers within an hour is refused. Settings, then **General**, lists what you have always allowed, so you can remove it.

In **Auto**, Codex can change files in the project. Anything more, such as another folder or the network, goes to Codex's own reviewer first. What the reviewer blocks comes to you, and if you allow it, Codex tries again.

> [!NOTE]
> Auto is the default. For agents without an Auto reviewer, such as Gemini, Diri falls back to **Ask first** instead of Full access.

An agent in its own terminal follows that agent's permission settings.

## What plugins can do

A [plugin](/docs/plugins/) runs only after you allow it in **Settings › Plugins**, where you see what it can do. An agent can add one, but allowing it is left to you. If its files change later, it doesn't start again until you have looked at it.

The code of a plugin's tab runs in a process of its own that can't open files, use the network or start programs. It has to ask Diri for everything, and Diri gives it only what you allowed.

This doesn't cover two things you may allow: programs that a plugin runs, and MCP servers that run on your computer. They can do anything you can. The skills of a plugin are instructions for your agents, which follow the access level you chose. An agent with full access runs as you, so it could also change the list of plugins you allowed.

On Windows, one gap is left. If someone found a way to break out of the JavaScript engine, their code could read your files and use the network. It still couldn't change your files or start programs.

## Where your data is kept

Diri keeps sessions, notes and settings in `~/.diri-odin`, a folder only your Mac user can open. The worktrees it makes are there too.

Extra Claude sign-ins are stored by Claude Code itself. Extra Codex sign-ins are in Diri's folder. Diri never shows or sends them. Your agents keep their conversations in their own folders.

## iPhone

[Phone access](/docs/iphone/) is off until you turn it on. Your iPhone talks to your Mac through Tailscale, which encrypts the connection. No Diri server is involved, and the Mac doesn't accept connections from outside your Tailscale network.

With a [custom address](/docs/iphone/#connect-without-the-tailscale-app), Diri accepts connections only from the Mac itself, and the VPN app or proxy you chose passes your iPhone's on. That app then decides who can reach Diri and encrypts the connection. The pairing code is still needed.

The pairing code gives full control of your sessions. If someone else may have seen it, click **Disconnect all iPhones** to get a new one. On a Tailscale network you share, turn on **Pair each iPhone on its own**. Then Diri also checks that the phone belongs to you.

## Remote machines

Diri connects with your Mac's own SSH. It never asks for your password, and your agent sign-ins are not copied. On the [remote machine](/docs/remote-hosts/) it keeps a small helper in your home folder, which runs as your user there.

## Computer use

Computer use is off until you install it from Settings. It needs two macOS permissions, **Accessibility** and **Screen Recording**. You can take them back in System Settings, under Privacy & Security.

An agent always asks before it uses a tab you have open in your own browser, whatever its access level. [Browser and computer use](/docs/computer-use/) has the details.

## Report a security problem

Please don't open a public issue. Send a [private report on GitHub](https://github.com/cristicretu/diri/security/advisories/new).
