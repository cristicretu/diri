---
title: Remote machines
description: Run chats, terminals and agents on a machine you reach over SSH. Add it once, start sessions there, and come back after your Mac sleeps.
lead: Add a machine you can reach over SSH and run sessions on it next to the ones on your Mac.
---

## What the machine needs

- Linux on x86_64 or arm64, a Mac with Apple silicon, or 64-bit Windows 10 or 11. A [Windows PC](#set-up-a-windows-pc) needs a few settings first.
- SSH access that works without typing a password. Diri uses your Mac's own SSH setup and can't answer a prompt.
- The agents you want to use. Diri can [install them](#install-agents) for you.

Try it in a terminal before you add it:

```sh
ssh devbox
```

The first time, SSH may ask whether you trust the machine. Answer that here. If it asks for a password, set up a key. If it asks for your key's passphrase, add the key to your Mac's SSH agent.

## Add a machine

1. Press <kbd>⌘</kbd><kbd>K</kbd> and choose **Connect a host…**.
2. Pick a machine from the list. Diri shows the names in your SSH config and your Tailscale devices.
   Git servers such as github.com are left out.
3. If it isn't listed, type its name or address, such as `devbox` or `you@server.example.com`, and choose **Connect to**.

The new session page is quicker for a machine in your SSH config: open the menu that says **This Mac** and choose **Connect to** and its name. That adds the machine and picks it for the session.

The first connection copies a small helper into `~/.diri-odin-host` on that machine. It needs no administrator rights and nothing else installed.

Settings, then **Hosts**, shows each machine with its processor, memory, disk, sessions and agents.

Agents there use your sign-ins from this Mac: Diri copies the one a session needs when you start it. To keep them off a machine, open **Accounts** next to it and choose its own login.

## Start a session there

On the new session page, open the menu that says **This Mac**, next to the project, and pick the machine. If your project's repository is in your home folder there too, the session starts in that copy.

To start somewhere else, open the project menu. It now lists the repositories in that machine's home folder, with the folders you used last at the top.

- Type a name to search the list.
- Type or paste a path, such as `/srv/api` or `~/src`, for any other folder. Press <kbd>Return</kbd> to use it.
- Choose **Choose folder…** to look through the folders there.

The project doesn't have to be on your Mac. If it is, the session is listed under that project. If not, it is listed with the sessions that have no project. **No project** starts in the home folder.

Chats there work with Claude, Codex and Gemini models. Every other agent can run there in its own terminal. For a plain terminal, find the machine in <kbd>⌘</kbd><kbd>K</kbd> and choose **New shell**.

Remote sessions have a small server icon in the sidebar. The sidebar's filter menu can show one machine at a time.

A few things stay on your Mac: files attached to a chat, computer use, and Diri's own tools for agents. In a remote chat, Codex and Gemini can't stop to ask you, so **Ask first** lets them read but not make changes.

## Run Claude in the cloud

With a Claude model and a git project, the same menu offers **Cloud**. Your message starts a session on Anthropic's machines, and it keeps going when your Mac sleeps. It opens in a terminal in Diri, with a link to the session on claude.ai.

- You need Claude Code signed in with a claude.ai account.
- Push your commits first, so Claude has them.
- Attachments, schedules and messages to another agent with <kbd>@</kbd> don't go to the cloud.

To pick one up on your Mac, press <kbd>⌘</kbd><kbd>K</kbd> on the new session page and choose **Continue a cloud session here…**. Commit your changes in that project first.

## Install agents

In Settings, then **Hosts**, choose **Set up…** from the machine's menu and press **Install agents…**. A machine with no agents shows the button in the list too. Tick the ones you want and press **Install**.

Diri runs each agent's own installer, for your user only and without an administrator. An agent that can't be installed that way is greyed out and says why. Some need Node.js or uv on the machine first.

Claude Code, Codex, Antigravity and Grok Build use your sign-ins from this Mac. For the others press **Sign in…** next to the agent: its own sign-in opens in a terminal on that machine, and you finish it from here.

## Set up a Windows PC

Windows itself is enough: you don't need WSL. One step happens at the PC, the rest in Diri.

1. In Settings, then **Hosts**, press **Set up a Windows PC…** and copy the line it shows.
2. On the PC, open PowerShell as administrator, paste the line and run it. You can run it again later if you need to.
3. It ends by showing a name such as `you@my-pc.local`. In Diri, press **Connect a host…** and type that name.
4. The first time, open the PC's menu in **Hosts** and choose **Set up…** to see its fingerprint. If it matches the one the PC showed, press **Trust**.

The line adds **OpenSSH Server** from Windows and starts it with the PC. It lets computers on the same network connect on port 22, and adds your Mac's public SSH key to your account. Administrators' keys go to `C:\ProgramData\ssh\administrators_authorized_keys`, other people's to `.ssh\authorized_keys` in their user folder.

**Set up…** shows which of these steps work and what to do about the first one that doesn't.

If you'd rather not run the line, do the same by hand: add **OpenSSH Server** in **Settings > System > Optional features**, set **OpenSSH SSH Server** to start automatically in **Services** and start it, then add your Mac's public key to the file named above. Only administrators and the system may have access to the administrators' file.

Keep Command Prompt as the shell Windows opens for SSH. It is the default. If someone changed it to PowerShell, Diri can't start sessions there and says so.

Moving a session to or from a Windows PC doesn't work yet.

## Wake a computer that is off

Diri can turn on a computer that supports Wake on LAN. Use a network cable: most computers can't be woken over Wi-Fi.

1. In the computer's BIOS, turn on **Wake on LAN**. Diri can't do this one for you.
2. In Diri, open the machine's menu in **Hosts** and choose **Set up…** while the computer is on. For a Windows PC, Diri fills in the network address. For others press **Find**, or type it.
3. On a Windows PC, the same page shows the settings that matter: the network adapter listens for Wake and may wake the PC, fast startup is off, and the PC stays awake when plugged in. Press the button under each one that isn't right. If your account there isn't an administrator, the page shows a line to run at the PC instead.
4. Shut the computer down and press **Wake** in **Hosts**. Diri connects when it has started. If you turned on Wake for the network adapter, restart the PC once first.

Diri only wakes a computer when you press **Wake**.

If nothing answers, check the network cable and the BIOS setting. If you are away from home, check the router too.

### Wake it from somewhere else

The steps above are enough on your home network. From elsewhere, enter your home address in **Set up…**, then add a port forwarding rule in your router:

1. In the router's DHCP settings, give the computer a fixed address.
2. Forward **UDP** port 9 to port 9 at your network's broadcast address. That is usually the computer's address with 255 as the last number, such as `192.168.1.255`. Forwarding to the computer's own address often fails, because the router forgets a computer that is off.
3. Make sure the rule is switched on.

If your internet provider blocks port 9, forward another outside port, such as 40009, to inside port 9. Enter the outside port in Diri.

Shut the computer down and try it from another network, such as your phone's, before you rely on it.

The forwarded port only wakes the computer. To connect to it from elsewhere, put both on Tailscale and use its Tailscale name. Tailscale can't wake a computer that is off.

Shutting a computer down ends the sessions on it. They pause while it sleeps, so set sleep to **Never** when plugged in.

## When the connection drops

The session runs on the remote machine. If your Mac sleeps, changes network or goes offline, it keeps going.

Diri reconnects by itself and fills in what you missed. A terminal shows **devbox is offline · Reconnecting…** until then. After a very long stretch of output, it redraws the current screen and older lines may be missing.

A chat waits about 45 seconds once the machine can't be reached. After that the reply ends with an error. When the machine is back, send a message to continue.

Restarting the remote machine ends what was running on it. The terminal then says **This session ended on devbox**. Click **Start again** to run it again.

## Disconnect

Diri closes the connection by itself when nothing needs it, so there is nothing to do at the end of the day.

To remove a machine, open Settings, then **Hosts**, and choose **Remove** from its menu. Sessions there keep running, and Diri tells you how many. To stop a session, close it before you remove the machine.

If a machine won't connect, see [Troubleshooting](/docs/troubleshooting/).
