---
title: Remote machines
description: Run chats, terminals and agents on a machine you reach over SSH. Add it once, start sessions there, and come back after your Mac sleeps.
lead: Add a machine you can reach over SSH and run sessions on it next to the ones on your Mac.
---

## What the machine needs

- Linux on x86_64 or arm64, a Mac with Apple silicon, or 64-bit Windows 10 or 11. A [Windows PC](#set-up-a-windows-pc) needs a few settings first.
- SSH access that works without typing a password. Diri uses your Mac's own SSH setup and can't answer a prompt.
- The agents you want to use. If the machine has none, press **Install Claude Code** next to it in **Hosts**. **Set up…** in its menu also offers Codex.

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

Agents there use your sign-ins from this Mac: Diri copies the one a session needs when you start it. To keep them off a machine, open **Accounts** next to it and choose its own login.

## Start a session there

On the new session page, open the checkout menu and pick the machine under **Run on**. Diri looks for a copy of the same repository in your home folder there and uses it. If you see **Not on devbox**, clone the project on that machine first. Otherwise the session starts in the home folder.

Chats there work with Claude, Codex and Gemini models. Every other agent can run there in its own terminal. For a plain terminal, find the machine in <kbd>⌘</kbd><kbd>K</kbd> and choose **New shell**.

Remote sessions have a small server icon in the sidebar. The sidebar's filter menu can show one machine at a time.

A few things stay on your Mac: files attached to a chat, computer use, and Diri's own tools for agents. In a remote chat, Codex and Gemini can't stop to ask you, so **Ask first** lets them read but not make changes.

## Set up a Windows PC

Do this once, at the PC. Windows itself is enough: you don't need WSL.

1. In **Settings > System > Optional features**, add **OpenSSH Server**.
2. Open **Services**, find **OpenSSH SSH Server**, set it to start automatically and start it.
3. Add your Mac's public SSH key to `.ssh\authorized_keys` in your user folder on the PC. If you are an administrator there, Windows reads `C:\ProgramData\ssh\administrators_authorized_keys` instead, and only administrators and the system may have access to that file.
4. On your Mac, run `ssh` with the PC's name once and answer **yes**.
5. Add the PC in Diri, as above.

In Settings, then **Hosts**, open the PC's menu and choose **Set up…**. The page shows which of these steps work and what to do about the first one that doesn't.

Keep Command Prompt as the shell Windows opens for SSH. It is the default. If someone changed it to PowerShell, Diri can't start sessions there and says so.

Moving a session to or from a Windows PC doesn't work yet.

## Wake a computer that is off

Diri can turn on a computer that supports Wake on LAN. Use a network cable: most computers can't be woken over Wi-Fi.

1. In the computer's BIOS, turn on **Wake on LAN**.
2. In Windows, open **Device Manager**, then the network adapter, and allow it to wake the computer under **Power Management**.
3. In **Control Panel > Power Options > Choose what the power buttons do**, turn off fast startup.
4. In Diri, open the machine's menu in **Hosts**, choose **Set up…** and press **Find** next to the network address while the computer is on. You can also type the address.
5. Shut the computer down and press **Wake** in **Hosts**. Diri connects when it has started.

Diri only wakes a computer when you press **Wake**.

If nothing answers, check the network cable and the BIOS setting. If you are away from home, check the router too.

On your home network this is all you need. To wake the computer from somewhere else, enter your home address on the same page, and set your router to forward that UDP port to the computer. Some routers forget a computer that is off, so try it before you rely on it.

The forwarded port only wakes the computer. To connect to it from elsewhere, put both on Tailscale and use its Tailscale name. Tailscale can't wake a computer that is off.

Shutting a computer down ends the sessions on it. Set sleep to **Never** too, or it may fall asleep while an agent works.

## When the connection drops

The session runs on the remote machine. If your Mac sleeps, changes network or goes offline, it keeps going.

Diri reconnects by itself and fills in what you missed. A terminal shows **devbox is offline · Reconnecting…** until then. After a very long stretch of output, it redraws the current screen and older lines may be missing.

A chat waits about 45 seconds once the machine can't be reached. After that the reply ends with an error. When the machine is back, send a message to continue.

Restarting the remote machine ends what was running on it. The terminal then says **This session ended on devbox**. Click **Start again** to run it again.

## Disconnect

Diri closes the connection by itself when nothing needs it, so there is nothing to do at the end of the day.

To remove a machine, open Settings, then **Hosts**, and choose **Remove** from its menu. Sessions there keep running, and Diri tells you how many. To stop a session, close it before you remove the machine.

If a machine won't connect, see [Troubleshooting](/docs/troubleshooting/).
