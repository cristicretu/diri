---
title: Sessions
description: How the sidebar groups your sessions, what the status marks mean, and how to snooze, settle, split, close, search and reopen them.
---
Every chat and terminal is a session with its own row in the sidebar. Rows are grouped by project, with the one you last wrote to at the top.

![The sidebar with sessions from three projects. Some are working, two need you](shot:sidebar)

## Status marks

| Mark | Meaning |
| --- | --- |
| Moving | The agent is working |
| Amber dot | It needs an approval or an answer |
| Green dot | It finished and you haven't looked yet |
| Red | It failed |
| Nothing | Nothing new since you last looked |

A folded project still shows a dot when a session inside it needs you. Hover a row for details.

## Notifications

Diri notifies you when a session finishes, fails or needs your input, unless you are looking at it. Click the notification to open the session. The number on the Dock icon is how many sessions are waiting for you.

Settings › Notifications has the sounds, and **Only when Diri is in the background** for fewer interruptions.

Turn on **Quiet hours** there and choose a start and end time, such as 22:00 to 8:00. The hours follow your computer’s clock every day. Agents keep working and the sidebar and Dock badge still update. Diri skips sounds, notifications and automatic reading aloud. When quiet hours end, one silent notification counts the sessions that finished, failed, paused for a usage limit or still need you. Anything you already opened is left out.

## Put sessions away

- **Snooze** hides a session until a time you pick. It comes back early if the agent needs approval, asks something new or fails.
- **Settle** files a finished session at the bottom of the sidebar. A new message or run brings it back.
- **Pin session** keeps it at the top.
- **Close session** removes it from the sidebar. Press <kbd>⌘</kbd><kbd>W</kbd> for the one you are in.

Hover a row for the snooze and settle buttons, or right-click it for the whole list. Snoozed and settled sessions wait under **Snoozed** and **Settled**.

If you close a chat while its agent is working, the agent finishes what it was doing and the result is in your history. Closing a terminal ends what runs in it. To be asked first, turn on **Ask before closing a session** in Settings › General.

## Reopen a closed session

Press <kbd>⇧</kbd><kbd>⌘</kbd><kbd>T</kbd> to bring back the last one, and again for the one before. Chats stay in history for good. Closed terminals can be reopened until you quit Diri.

## Find an old conversation

- <kbd>⌘</kbd><kbd>K</kbd> searches sessions, messages and commands. It also finds conversations you had in Claude Code or Codex outside Diri.
- <kbd>⌘</kbd><kbd>Y</kbd> opens **Session history**, with every past session by date. <kbd>Return</kbd> opens one the way you last used it, as a chat or a terminal. <kbd>⌥</kbd><kbd>Return</kbd> opens it the other way.

## Several at once

Hold <kbd>⌘</kbd> and click rows to select them, or hold <kbd>⇧</kbd> for a range. Right-click the selection to snooze, settle or close them all, or to choose **Open in split**.

## Splits

Press <kbd>⌘</kbd><kbd>D</kbd> to split to the right and <kbd>⇧</kbd><kbd>⌘</kbd><kbd>D</kbd> to split below. <kbd>⌘</kbd><kbd>J</kbd> adds a terminal to the right. You can also drag a row from the sidebar onto any side of any part, or onto the window's edge to place it along the whole split. A split holds up to six sessions: chats, terminals, notes and browser pages in any mix.

To move a part, drag it by its name. The other parts make room as you go, so you see the result before you let go. Drop it in the sidebar to give the session a row of its own. You can also drag the rows of a split up and down in the sidebar to change their places. <kbd>Esc</kbd> cancels a drag and <kbd>⌘</kbd><kbd>Z</kbd> undoes it.

Double-click a name to make that part big, and again to show them all. Right-click the small map beside a split in the sidebar to stack the parts, put them side by side or take the split apart.

Drag a divider to resize. It catches at halves and thirds; hold <kbd>⌥</kbd> to place it anywhere. Double-click it to make the sizes equal. <kbd>⌘</kbd><kbd>[</kbd> and <kbd>⌘</kbd><kbd>]</kbd> move between the parts.

To close the session in a part, press <kbd>⌘</kbd><kbd>W</kbd>, middle-click its name, or click the ✕ beside it. <kbd>⇧</kbd><kbd>⌘</kbd><kbd>T</kbd> brings it back in the same place. To take it out and keep it open, right-click its row and choose **Take out of split**.

## Sessions started by an agent

When an agent starts other sessions, or you tag an agent in a chat, they sit under the session they came from. Click the arrow on the parent to fold them away.

## Projects

A project is a folder. Press <kbd>⌘</kbd><kbd>P</kbd> to find any folder on your Mac and start a session there, which also adds it to the sidebar. Click a project's icon to change it.

Drag projects or sessions to put them in your own order. To go back, right-click the project and choose **Sort by latest message**. **Remove project** takes it out of the sidebar.

To move a chat to another project, drag its row onto the project's name, or right-click it and choose **Move to project…**. **Choose folder…** there takes any folder, also one inside a project. The next message runs in the new folder. Files the agent already changed stay where they are. A chat in a worktree can only move within its repository.

The filter button beside **New** shows one project at a time.

To see every session that is working or waiting for you in one place, drag down the small handle under **New**, click it, or press <kbd>⌘</kbd><kbd>.</kbd>. The handle is there while a session is active. Do the same again to put them back in their projects.

## Spaces

Spaces keep some projects apart from the rest, such as a client's from your own. The sidebar shows one space at a time. Your accounts and settings are the same in all of them.

To make one, right-click a project and choose **Move to new space**, or press <kbd>⌘</kbd><kbd>K</kbd> and type **New space**. You can also drag a project to the bottom of the sidebar. The rest of your projects stay together in the first space. You can have up to six.

Switch by clicking a space at the bottom of the sidebar, swiping sideways on the sidebar with two fingers, or pressing <kbd>⌃</kbd><kbd>⌘</kbd><kbd>←</kbd> or <kbd>→</kbd> (<kbd>Ctrl</kbd><kbd>Alt</kbd><kbd>PgUp</kbd> or <kbd>PgDn</kbd> on Linux and Windows). Over a session, a short, slow swipe closes it or marks it unread, and a quick or longer one switches space. Each space opens with the session you left it with. A dot on a space means a session there has finished or needs you.

Click the open space to change its name, color, theme and icon. Right-click a space to move it or merge it into the one beside it. Merging moves its projects and closes nothing.

## Usage

The bottom of the sidebar shows what today's work would cost at API prices. This is an estimate, and it isn't what your plan charges. Click it for your Claude and Codex limits. Settings › Usage has the last 7 and 30 days.
