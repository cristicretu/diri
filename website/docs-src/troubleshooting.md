---
title: Troubleshooting
description: Find the message Diri shows you and what to do about it, for agents, terminals, remote machines, your iPhone, updates and more.
lead: Find the message you see, then try the fix next to it.
---

## Agents and chats

| Message | What to do |
| --- | --- |
| **claude not installed**, **codex not installed** or **agy not installed** | Install that agent, check that it runs in a terminal, then open the model list again. |
| **Sign in to Codex in its own CLI first** | Run `codex login` in a terminal, then send the message again. Other agents show the same message with their name. |
| **Failed to launch** an agent | Run the agent once in a terminal. It usually explains what is wrong there. |
| **This reply was interrupted. Send a message to continue.** | The agent stopped partway, for example because the Mac restarted. Send any message and it carries on. |
| **Usage limit · resumes at** a time | Wait, and the chat continues by itself. With a second account for that agent, click **Switch to** it. |
| **Running in another app. When it ends there, it continues here.** | The same conversation is open somewhere else. Close it there. |
| **Couldn't find this conversation's history** | The agent's own file for this conversation was moved or deleted. Start a new session. |

### An agent changes files without asking

Check the permission mode next to the message box. **Full access** runs everything without asking; **Auto** asks before risky actions with Claude and Codex and falls back to **Ask first** for Gemini and other agents. See [Privacy and security](/docs/security/).

## Terminals

| Message | What to do |
| --- | --- |
| **The shell closed as soon as it opened** | Something in your shell's startup file ends it. Undo your last change there, then click **Restart**. |
| **The shell exited with an error** | Read the last lines above the message, then click **Restart**. |

## Browser

| Message | What to do |
| --- | --- |
| **Nothing is running on localhost:3000** | Start your development server, then try again. The number is the port in the address. |
| **You're offline** | Check your network. |
| **Can't make a secure connection to** a site | The site's certificate has a problem. For a local server, try `http://` instead of `https://`. |

## Remote machines

| Message | What to do |
| --- | --- |
| **Can't reach devbox** | Hold the pointer over it to see the reason from SSH. Then run `ssh devbox` in a terminal. It has to connect without asking you anything. |
| **No answer to Wake** | Check the computer's network cable, its BIOS and, away from home, your router. See [Wake a computer that is off](/docs/remote-hosts/#wake-a-computer-that-is-off). |
| **devbox is offline · Reconnecting…** | Wait. Your session keeps running there. Check that the machine is on and your network works. |
| **This session ended on devbox** | The program ended or the machine restarted. Click **Start again**. |
| **Not on devbox** | Diri found no copy of this repository there. Clone it in your home folder on that machine. |
| An agent **runs on this Mac only** | Chats on remote machines work with Claude, Codex and Gemini. Run the other agent in a terminal there. |
| A system **is not supported** | Use Linux on x86_64 or arm64, a Mac with Apple silicon, or 64-bit Windows. |

## iPhone

| Message | What to do |
| --- | --- |
| **Tailscale isn't connected on this Mac** | Open Tailscale on the Mac and sign in. |
| **Diri 1.0 is still answering your iPhone** | Quit Diri 1.0. The new one takes over. |
| **Couldn't reach your Mac** | Wake the Mac, open Diri, and check that Tailscale, or the VPN you use instead, is connected on both. With a custom address, also check that it leads to `127.0.0.1:7380` on the Mac. |
| **Another app on this Mac is using port 7380** | Quit that app, or turn off **Custom address** to use Tailscale. |
| **That code no longer works** | Scan the code that **Phone access** shows on the Mac now. |
| **This iPhone uses another Tailscale account** | Sign in to Tailscale with the same account as on the Mac. |
| **Diri on your Mac and on this iPhone don't match** | Update both, then scan the code again. |
| **Diri can't use the camera** | Allow the camera in the iPhone's Settings, or paste the link. |

## Notifications

If Settings says **Notifications for Diri are off in System Settings**, click **Open System Settings** and allow them.

If they are on but you see none, look at **Only when Diri is in the background**. With that on, Diri stays quiet while you are using it.

## Computer use

| Message | What to do |
| --- | --- |
| **Couldn't download. Check your connection and try again.** | Check your network, then click **Try again**. |
| **The download didn't match** or **isn't signed** | Diri refused a damaged download. Click **Try again**. |
| **Load the Diri extension in** your browser | Finish adding the extension there, or click **Open again** for the steps. |

## Updates

**Diri didn't restart** means something kept the app open. Quit Diri yourself, and the update installs as it quits. Your sessions keep running.

**Check failed** at the bottom of Settings, **General**, shows the reason. Check your network, then click **Check for updates**.

## Still stuck?

Search or open an [issue on GitHub](https://github.com/cristicretu/diri/issues). Say what you did, what you saw and your version, which is at the bottom of Settings, **General**. Remove private names and code from any screenshot.
