---
title: Accounts and usage
description: How agents sign in, how to keep several Claude Code or Codex accounts, what happens at a usage limit, and how Diri estimates what you spend.
---
Diri has no account. Each agent uses its own sign-in, and you pay its provider as you do today. If an agent already works in your terminal, it works in Diri.

## Add another account

You can keep several Claude Code and Codex accounts, for example one for work and one of your own.

1. Press <kbd>⌘</kbd><kbd>,</kbd> and open **Accounts**.
2. Click **Add Claude Code account** or **Add Codex account**. A terminal opens with the agent’s own sign-in.
3. Finish signing in. The account appears in the list with its email address.

The account you already had stays in the list. Other agents have one account, which you manage in the agent itself.

## See and switch accounts

With two or more accounts for an agent, its logo under the message box carries a badge: the icon of the account’s company, or its first letter. Rest the pointer on the logo to see the account, how much it has left and the others. Click the logo to go back to the one you used last, or pick another from the list. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>A</kbd> does the same: press it once for the last one, or keep <kbd>⌘</kbd> down and press <kbd>A</kbd> again to go through them.

You can also open **Settings › Accounts** and click **Use** next to an account. Every chat with that agent uses it from its next message, and the conversations stay as they are. Restart an agent that is running in a terminal to be sure it uses the new account.

To take an account off the list, move the pointer over it and click **Remove**.

| The row says | What it means |
| --- | --- |
| In use | New messages go through this account. |
| Limited until… | It reached its usage limit and frees up at that time. |
| Not signed in | The sign-in wasn’t finished. |
| Sign in again | The account came from Diri 1.0 and needs a new sign-in. |

## When you reach a limit

A chat that reaches its usage limit pauses and shows when it will go on, such as **Usage limit · resumes at 14:00**. Diri continues it by itself shortly after that, even if you have closed the window or quit the app. If the provider doesn’t say when the limit ends, Diri tries again every 15 minutes.

If you have another account with room, the chat offers to switch to it.

With two accounts for the same agent, you can turn on **Switch accounts when one runs out** in **Settings › Accounts**. A session that reaches its limit then goes on with the next account that has room, and says which one it continued on.

## How much of your plan is left

Click the cost at the bottom left of the sidebar. It shows how much of each limit you have used, such as the 5-hour and weekly ones, next to today’s cost and tokens. The limits come from Claude and Codex themselves.

## What you spend

**Settings › Usage** shows cost or tokens for today, the last 7 days or the last 30. You can see which agents and models they went to, and how much of the input was cached.

> [!NOTE]
> The cost is an estimate at the price each provider charges for API use. If you pay for a subscription, it isn’t what you will be billed.

Diri counts Claude Code, Codex, Gemini, Pi and OpenCode from the logs they keep on your Mac, so sessions you ran outside Diri are included. Sessions on remote machines are not. Prices come from a public list that Diri updates at most once a day. A model without a listed price shows **—** for the cost, and its tokens are still counted.
