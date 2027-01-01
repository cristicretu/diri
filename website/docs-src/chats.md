---
title: Chats
description: Choose a model, send messages while an agent works, answer approvals and questions, tag another agent, attach files, dictate, and go back.
---
## Model and effort

Click the model's name in the message box. The agent's other models appear above it, and the logos beside it are your other agents. Point at a logo to see its models.

Point at a model and a line appears beside its name. Click a spot on the line to take that model at that level of thinking, or click the name to keep the level shown. The levels depend on the model, and **Default** uses the agent's own setting. The level holds for that chat only. New chats start at the one you last chose for the model on the home page.

From the keyboard, type to search every agent's models. <kbd>↑</kbd> <kbd>↓</kbd> move between models, <kbd>←</kbd> <kbd>→</kbd> change the level, <kbd>Tab</kbd> goes to the next agent and <kbd>Return</kbd> takes the model.

With Claude, **Code Mode** stands beside the model's name. Turn it on and Claude runs its tools from code, several at a time. It is set when a chat starts, so a chat that began without it doesn't show it.

With Codex, **Persistent** and its speed stand after the level. With Persistent on, each message becomes the chat's goal and Codex keeps working, turn after turn, until it is done; Stop pauses it. The speed word turns on the faster speeds the model offers, such as **Fast**; point at it to see what that costs. Click it again for the next one, and once more for the standard speed. Both are set for each chat; the speed picked on the home page is what new chats start with.

Only agents installed on your Mac are listed. If you are signed out of one, its list says so, and clicking that line starts the sign-in.

The small meter beside the button shows how full the conversation's context is.

## Permissions

Click the word beside the model, such as **Auto**, to change what the agent does without asking. Only the modes that agent has are listed.

| Mode | What it does |
| --- | --- |
| **Full access** | Runs everything without asking |
| **Auto** | Asks only before risky actions. Works with Claude and Codex. With Gemini and other agents it falls back to **Ask first** |
| **Ask first** | Asks before edits and commands. Works with Claude, Codex and Gemini |
| **Plan** | Reads and plans, changes nothing |

New chats start in **Auto**. To change that for one project, choose a mode, then click the word again and pick the line at the top, such as **Use Plan for new chats in storefront**. The line is there only when the project starts its chats in another mode. To change it everywhere, use **New chats start in** in Settings › General.

## Approvals

An agent that needs permission shows a card above the message box.

![A card asking to run pnpm db:migrate on staging, with Deny, Always allow and Allow once](shot:approval)

- **Allow once** lets this one action run. <kbd>Return</kbd> does the same when the box is empty.
- **Always allow** lets the same kind of action run in this project from now on. Diri doesn't offer it for destructive commands.
- **Deny** refuses it. So does <kbd>Esc</kbd>. To say why, type a note and send it instead.

A request nobody answers within an hour is denied. To take back an **Always allow**, go to **Always allowed** in Settings › General.

## Questions

When an agent asks you to choose, press the number of an option, or use <kbd>↑</kbd> <kbd>↓</kbd> and <kbd>Return</kbd>. You can also type your own answer in the box. <kbd>Esc</kbd> dismisses the question.

## Send while it works

You can keep writing during a run. By default your message waits just above the box and goes out when the agent finishes. Point at a waiting message and click **Steer** to send it now or × to remove it, or click its text to edit it. If you stop the agent, nothing more goes out until you press **Send now** or write something.

- <kbd>⌘</kbd><kbd>Return</kbd> sends this message straight into the run.
- <kbd>⇧</kbd><kbd>⌘</kbd><kbd>Return</kbd> sends the oldest waiting message now.
- <kbd>⌥</kbd><kbd>↑</kbd> in an empty box takes the last waiting message back to edit.

To always send straight away, set **Follow-up messages** to **Send now** in Settings › General. <kbd>⌘</kbd><kbd>Return</kbd> then makes one message wait. Claude, Codex, Gemini and OpenCode accept messages during a run. With other agents the message waits, and **Send first** puts it ahead of the others.

**Stop** ends the run, including any agents you tagged.

## Suggested next message

After a reply from Claude or Codex, an empty box can show a suggested next message in grey. <kbd>Tab</kbd> or <kbd>→</kbd> puts it in the box, where you can edit it before sending. <kbd>Esc</kbd> hides it.

Each suggestion counts toward that agent's usage. Claude's are written by Sonnet, which reads only the end of the chat, so they cost very little even in a long one. To turn them off, go to Settings › General › Agents and switch off **Suggest next message** under Claude or Codex.

## Tag another agent

Type `@` and a name, such as `@Codex` or `@Opus`. The agent you tag reads the recent messages and replies in the same chat. The chat's own agent stays quiet unless you tag it too.

```text
@Codex review the change above. Look for cases where the discount is applied twice.
```

You can tag several at once. The `@` menu also lists files in the project, so you can point at one by name.

## Attach files and dictate

Drag files onto the chat, paste them with <kbd>⌘</kbd><kbd>V</kbd>, or use **Attach files**. A pasted screenshot works too. A message can carry up to eight.

To give a file to another session, drop it on that session in the sidebar. Hold it there for a moment and the session opens, so you can carry on and drop the file inside. Folded projects open the same way. If you leave without dropping, you are back where you were.

Click the microphone to dictate. Words appear as you speak. The tick keeps them, and the cross or <kbd>Esc</kbd> puts the box back as it was.

## Open what the agent mentions

Click a file, picture or link in a chat. What you work in opens on the right, and what you look at opens over the chat.

- **Code and text** open in **All files**, at the line when the agent names one. Markdown shows formatted, and the `<>` button switches to its source.
- **Pictures and videos** open over the chat. Pinch, or hold <kbd>⌘</kbd> and scroll, to zoom a picture. <kbd>←</kbd> and <kbd>→</kbd> go through the chat's pictures, and <kbd>Esc</kbd> closes it.
- **A video shown in a reply** plays where it is, on a Mac, and on Linux when `ffmpeg` is installed. Drag along its timeline to move through it, or click the button in its lower right corner to open it over the chat.
- **Audio** plays where it is: in a reply, in the step that read or made it, and in an attachment. Click along its waveform to move through it. It goes on when you scroll away or open another chat, with its controls at the top. This is on a Mac, and on Linux when `ffmpeg` is installed.
- **Pages, PDFs and `localhost` links** open in a browser beside the chat. Other links open in your usual browser.

Hold <kbd>⌘</kbd> as you click to use the default app instead. Right-click a file for **Show in Finder** and **Copy path**.

## Edit, retry, fork and revert

Hover a message, or right-click it, once the agent has stopped.

- **Edit** puts your message back in the box. Sending it continues from that point.
- **Retry** asks for the reply again.
- **Fork from here** starts a new session from that point and leaves this one alone.
- **Reply** quotes one answer, so the agent knows which you mean.
- **Revert to before this message** restores the project's files as well as the conversation. It needs a git repository, and asks you to click again before it does anything.

> [!WARNING]
> Reverting puts files back to how they were before that message. Commit anything you want to keep first.

To quote part of a reply, select the text and choose **Quote**. To keep it, choose **Note**: it opens as a new [note](/docs/notes/) beside the chat.

## Usage limits

When an agent reaches its plan's limit, the chat shows the time it resumes and continues by itself then. If you have another account with room left, you can switch to it there. See [Accounts](/docs/accounts/).
