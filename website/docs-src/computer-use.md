---
title: Browser and computer use
description: Open web pages beside a session, let agents use your browser and Mac apps in the background, and see what they need your permission for.
lead: Diri has a browser of its own for you. Agents can also use web pages and Mac apps in the background while you work on something else.
---
## Open a page in Diri

Press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>B</kbd>. Type an address, a port or a search:

| You type | What opens |
| --- | --- |
| `3000` | `http://localhost:3000` |
| `example.com` | The site |
| Anything else | A Google search |

A new browser tab also lists the servers running for your project and the pages you opened recently. Put the browser beside a chat to watch a page while an agent changes it. You stay signed in to sites between visits.

Agents can open a page here to show you something. They don’t click or type in this browser.

## Let agents use web pages

Ask for it in any chat, or in Claude Code or Codex in a terminal:

> Go through checkout on localhost:3000 and tell me what looks wrong.

Without any setup, the agent works in a separate browser that stays out of sight and isn’t signed in to anything. You need Chrome, Chromium, Brave, Edge or Helium installed.

### Let them use your own browser

Connect your browser if agents should see pages where you are signed in.

1. Open **Settings › Computer use** and click **Guided setup** (or **Set up** next to **Your browser**).
2. Your browser opens its extensions page, and Finder highlights the `browser-extension` folder.
3. Turn on **Developer mode** in the top-right corner of the extensions page, then drag the `browser-extension` folder onto the page.
4. Diri detects the connection automatically and returns you to your chat.

This works in Chrome, Arc, Brave, Edge, Chromium, Vivaldi and Helium. The first time a chat needs a web page, Diri also offers to set this up. If you choose **Not now**, agents keep using the separate browser.

Agents open their own tabs in the background, in a tab group named after the chat. An agent that wants a tab you already have open asks first, whatever permission mode the chat is in. From a terminal there is nowhere to ask, so the answer is no.

> [!WARNING]
> In a connected browser, an agent can do what you can do on the sites you are signed in to. Use **Ask first** if you want to approve each step.

The extension doesn’t read your cookies, saved passwords or history, and it hides what is typed in password fields. Your browser may show a bar saying that Diri is debugging it while an agent works.

## Let agents use Mac apps

Agents can read, click, type and scroll in other apps, including the iOS Simulator. A small pointer shows where each agent is working. Your own pointer stays free, and the app stays in the background.

> Open the order export in Numbers and check the totals against the invoices.

This needs two macOS permissions, **Accessibility** and **Screen Recording**. Web pages need neither. **Settings › Computer use** shows what is enabled and walks you through setup step by step.

Only one agent at a time can use a window or a tab. If an app does come to the front, Diri puts yours back and the agent tells you. Ask the agent if you want to see the app.

## What they ask for

| | Full access and Auto | Ask first |
| --- | --- | --- |
| Open and use web pages | Goes ahead | Asks |
| Use Mac apps | Goes ahead | Asks |
| Use a tab you already have open | Asks | Asks |

[Chats](/docs/chats/) explains the permission modes. Agents on remote machines can’t use your browser or your apps.
