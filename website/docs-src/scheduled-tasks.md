---
title: Schedules and events
description: Run an agent at a set time, or when something happens in Slack, GitHub, Linear, Sentry or Vercel. Covers missed runs, waking the Mac and replies.
lead: Start an agent at a set time, or when something happens in another app.
---
## Schedule from a message

Press <kbd>⌘</kbd><kbd>T</kbd> and write the time with the task, first or last:

```text
every weekday at 9, check CI and fix flaky tests
```

Diri shows the schedule and its next run in the message box. Press <kbd>Return</kbd> to save it. Click ✕ to send the message now instead.

![The message box with a task that starts with “every weekday at 9”, and beside the model: Every weekday at 9:00, next Mon 9:00](shot:new-schedule)

These all work: `every 2 hours`, `every monday at 10`, `every mon, wed and fri at 8:30`, `tomorrow at 8`, `in 20 minutes`. A bare hour from 1 to 6 means the afternoon, so write `5am` for the morning.

In an open chat, type `every morning` by itself to repeat that chat's first task. You can also ask any agent to make or change a schedule.

## Use the Scheduled page

Press <kbd>⌘</kbd><kbd>K</kbd> and choose **Scheduled tasks**. Once you have a schedule, a clock at the top of the sidebar opens the same page.

![The Scheduled page with three active schedules and a paused one, each with its next run and a switch](shot:schedules)

1. Click **New**.
2. Write the prompt, and pick the project and agent.
3. Under **Repeat**, choose once, every few minutes or hours, every day, weekdays or chosen days.
4. Set the time and click **Save**.

The shortest interval is 5 minutes.

The switch beside a schedule pauses it. Open a schedule to edit or delete it, see its recent runs, or click **Run now**, which works on paused schedules too.

## What a run does

The first run opens a session named after the schedule. Later runs continue in that session, so the agent can see what it did before. If you close the session, or change the agent or project, the next run opens a new one.

- A run waits if you are using the session.
- If the last run is still working when the next is due, the new one is skipped.
- A run uses the project's access mode, so it can stop and wait for your approval.
- Runs work with Diri's window closed.

You get an alert only when a run fails.

## When the Mac is asleep

A run that came due while the Mac slept starts when it wakes, if it is no more than 12 hours late. If several were missed, only the newest runs.

To run on time, open the schedule and turn on **Wake the Mac for each run**. The first time, click **Set up** and allow Diri under Login Items in System Settings. Diri then wakes the Mac 2 minutes early and keeps it awake while the run works, for up to 2 hours.

## Start an agent from an event

Open **Settings → Events**, click **Add source** and choose one:

| Source | What you need |
| --- | --- |
| Slack | An app token and a bot token. Starts when someone mentions your Slack app. |
| GitHub | Paste Diri's URL and secret into the repository's webhook settings. |
| Linear, Sentry, Vercel | Paste Diri's URL there, and their secret into Diri. |
| Webhook | Send requests to Diri's URL, signed with its secret. |
| Folder, Git | A folder or repository on this Mac to watch. |
| Command | A command to run on repeat. Starts when the command fails. |

Choose the agent and project, then click **Add**.

> [!NOTE]
> Diri's URL works only on this Mac. For GitHub, Linear, Sentry, Vercel and outside webhooks, you need a tunnel such as Tailscale Funnel or cloudflared. Slack needs none.

Related events stay together. One Slack thread, pull request or issue keeps one session. Your Mac has to be awake to receive events.

### Add routes

A route says which events start which agent. Each source starts with one. Ask an agent for more:

```text
When a pull request opens in storefront, review it with Codex.
```

Connect the source first. Agents can make and change routes, but you enter tokens yourself in Settings. **Recent events** there shows what arrived and what it started. Click **Replay** to run one again.

### Approve replies

Text from outside can contain instructions meant to trick an agent. A session started by an outside event is marked **Untrusted**, and the agent is told to treat the event as information only.

When the agent wants to answer in Slack, GitHub or Linear through Diri, its reply appears above the message box. Choose **Approve and send**, **Edit** or **Dismiss**. GitHub and Linear also need a token under **More options → Token for replies**.

> [!WARNING]
> This covers replies sent through Diri. An agent that uses its own tools, such as `gh`, follows the session's access mode. See [Security](/docs/security/).
