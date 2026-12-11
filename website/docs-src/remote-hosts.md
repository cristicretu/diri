---
title: Remote machines
description: Run chats, terminals and agents on a machine you reach over SSH. Add it once, start sessions there, and come back after your Mac sleeps.
lead: Add a machine you can reach over SSH and run sessions on it next to the ones on your Mac.
---

## What the machine needs

- Linux on x86_64 or arm64, or a Mac with Apple silicon.
- SSH access that works without typing a password. Diri uses your Mac's own SSH setup and can't answer a prompt.
- The agents you want to use, installed and signed in on that machine. Your sign-ins on this Mac are not copied.

Try it in a terminal before you add it:

```sh
ssh devbox
```

The first time, SSH may ask whether you trust the machine. Answer that here. If it asks for a password, set up a key. If it asks for your key's passphrase, add the key to your Mac's SSH agent.

## Add a machine

1. Press <kbd>⌘</kbd><kbd>K</kbd> and choose **Connect a host…**.
2. Pick a machine from the list. Diri shows the names in your SSH config and your Tailscale devices.
3. If it isn't listed, type its name or address, such as `devbox` or `you@server.example.com`, and choose **Connect to**.

The first connection copies a small helper into `~/.diri-odin-host` on that machine. It needs no administrator rights and nothing else installed.

Settings, then **Hosts**, shows each machine with its processor, memory, disk, sessions and agents.

## Start a session there

On the new session page, open the checkout menu and pick the machine under **Run on**. Diri looks for a copy of the same repository in your home folder there and uses it. If you see **Not on devbox**, clone the project on that machine first. Otherwise the session starts in the home folder.

Chats there work with Claude, Codex and Gemini models. Every other agent can run there in its own terminal. For a plain terminal, find the machine in <kbd>⌘</kbd><kbd>K</kbd> and choose **New shell**.

Remote sessions have a small server icon in the sidebar. The sidebar's filter menu can show one machine at a time.

A few things stay on your Mac: files attached to a chat, computer use, and Diri's own tools for agents. In a remote chat, Codex and Gemini can't stop to ask you, so **Ask first** lets them read but not make changes.

## When the connection drops

The session runs on the remote machine. If your Mac sleeps, changes network or goes offline, it keeps going.

Diri reconnects by itself and fills in what you missed. A terminal shows **devbox is offline · Reconnecting…** until then. After a very long stretch of output, it redraws the current screen and older lines may be missing.

A chat waits about 45 seconds once the machine can't be reached. After that the reply ends with an error. When the machine is back, send a message to continue.

Restarting the remote machine ends what was running on it. The terminal then says **This session ended on devbox**. Click **Start again** to run it again.

## Disconnect

Diri closes the connection by itself when nothing needs it, so there is nothing to do at the end of the day.

To remove a machine, open Settings, then **Hosts**, and choose **Remove** from its menu. Sessions there keep running, and Diri tells you how many. To stop a session, close it before you remove the machine.

If a machine won't connect, see [Troubleshooting](/docs/troubleshooting/).
