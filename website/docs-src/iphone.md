---
title: iPhone
description: Connect the Diri app on your iPhone to your Mac. Follow your sessions, answer agents, start work and read your notes while you are away.
lead: The iPhone app shows the sessions on your Mac and lets you answer, start and stop them.
---

## Get the app

The app is in public beta. Install it through [TestFlight](https://testflight.apple.com/join/82BeaW5c). It needs iOS 17 or newer and also runs on iPad.

Your iPhone reaches your Mac through [Tailscale](https://tailscale.com/download), a private network between your own devices. Install it on both and sign in with the same account. Being on the same Wi-Fi is not enough without it.

## Connect your Mac

1. On your Mac, open Diri's settings, go to **Phone access** and turn on **Use Diri from your iPhone**.
2. On your iPhone, tap **Scan pairing code** and point it at the code on your Mac.

If you can't scan, click **Copy link** on the Mac, get the link to your iPhone, and tap **Paste link**.

> [!WARNING]
> Treat the code like a password. Anyone who has it and is on your Tailscale network can control your sessions.

To give each phone its own code, turn on **Pair each iPhone on its own**. Each code then works once and runs out after 10 minutes. iPhones you already use have to scan again.

You can connect more than one Mac. Tap the gear in the sidebar, then **Connect a Mac…**.

## Keep the Mac reachable

The phone works even when Diri's window is closed. While a phone can connect, Diri keeps the Mac from falling asleep on its own. Closing the lid or choosing Sleep still cuts the connection.

If your Mac is out of reach, you can still write a reply. It waits on the iPhone and goes out when the Mac answers.

## What you can do

- **See what needs you.** Sessions are grouped by project. The ones waiting for an answer say **Needs you**.
- **Answer.** Approve a request with **Allow once**, refuse it with **Deny**, or reply to a question. If you type while a request is open, your message refuses it and tells the agent why.
- **Send messages.** Add pictures or dictate. While an agent works, **Queue** holds your message until the turn ends. Touch and hold it and choose **Steer** to send the message now.
- **Start something.** Pick a project or open a folder, choose a model and access level, and write the message. You can also open a terminal.
- **Use a terminal.** Type with extra keys above the keyboard. **Resize to this phone** makes the text fit, and **Resize back to Mac** undoes it.
- **Review changes.** Open a session's changes to read the diff.
- **Tidy up.** Swipe a session to settle it. Touch and hold for **Stop** and **Close session**.
- **Switch spaces.** Tap a [space](/docs/sessions/#spaces) at the bottom of the list, or swipe sideways beside the sessions. Touch and hold a project to move it to another space or a new one.

Sessions on your [remote machines](/docs/remote-hosts/) are in the list too. New sessions started from the phone run on the Mac.

## Notifications

The iPhone app doesn't send notifications. Open it to see what needs you. Notifications on the Mac are in Diri's settings, under **Notifications**.

## Notes

Notes from your Mac open on the iPhone. Ones you have opened stay on the phone, so you can read and edit them offline. Your edits go to the Mac when it answers.

If a note changed in both places, the app asks which to keep: **Use the Mac's version** or **Keep mine**.

## Disconnect

- **One Mac, from the iPhone:** tap the gear, choose the Mac, then **Forget**. You need its code to connect again.
- **One iPhone, from the Mac:** in **Phone access**, click **Remove** next to it. This needs **Pair each iPhone on its own**.
- **Every iPhone:** click **Disconnect all iPhones**. Diri makes a new code and the old one stops working.
- **For now:** turn off **Use Diri from your iPhone**. Your phones can connect again when you turn it back on.
