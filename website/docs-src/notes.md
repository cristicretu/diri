---
title: Notes
description: Keep plans, checklists and tables beside your sessions. Agents can read your notes, tick off to-dos and write new notes for you.
lead: Keep a plan or a checklist next to your sessions, and let agents read and update it.
---
## Make a note

Press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>N</kbd>. The note opens in the current project and gets its own row in the sidebar. Type a title, then start writing. Notes save as you type.

To make a note from part of a chat, select the text and choose **Note**. Headings, lists, code and tables stay as they are.

You can also ask an agent to write one:

```text
Make a note with a launch checklist for storefront.
```

It opens beside the chat.

![A note with a short introduction, a checklist with two items ticked, a table and a numbered list](shot:note)

## Add blocks

Type `/` on an empty line to choose a block. You can also type these at the start of a line:

| Type | To get |
| --- | --- |
| `#`, `##` or `###`, then a space | Heading 1, 2 or 3 |
| `-`, then a space | Bullet list |
| `1.`, then a space | Numbered list |
| `[]`, then a space | To-do |
| `>>`, then a space | Toggle |
| `>`, then a space | Quote |
| Three backticks | Code |
| `---` | Divider |
| `$$` | Equation |

Callouts and tables are in the `/` menu.

| Keys | What they do |
| --- | --- |
| <kbd>⌘</kbd><kbd>I</kbd>, <kbd>⌘</kbd><kbd>E</kbd> | Italic, code |
| <kbd>Tab</kbd>, <kbd>⇧</kbd><kbd>Tab</kbd> | Move a list item in or out |
| <kbd>⌘</kbd><kbd>⇧</kbd><kbd>↑</kbd>, <kbd>⌘</kbd><kbd>⇧</kbd><kbd>↓</kbd> | Move a block |
| <kbd>⌘</kbd><kbd>↩</kbd> | Leave a code block, table or equation |
| <kbd>Esc</kbd> | Select the block |

You can also drag a block by the handle to its left. Drag in the margin to select several blocks, then copy, duplicate or delete them together.

## Tables

Add a table from the `/` menu. The first row is the header, and a table can have up to 8 columns.

Click the table to edit it as text, with one row per line and `|` between cells:

```text
Task | Owner
Guest checkout | Claude
Receipt emails | Codex
```

Hover the table to add a row or column, drag rows and columns into a new order, or drag a border to change a column's width.

## Start a chat from a to-do

Hover over an unchecked to-do and click **Ask agent**, or place the cursor in it and press <kbd>⌘</kbd><kbd>Return</kbd> (<kbd>Ctrl</kbd><kbd>Enter</kbd> on Linux and Windows).

The lines that go to the agent stay bright and the rest of the note dims. At first that is the to-do, the note title, the nearest heading and the indented list items below the to-do. Click a dimmed line to send it too, or drag over several. Click a bright one to leave it out. A closed toggle sends only its title; open it first to send what is inside.

A message box opens under the to-do. Add anything the note doesn't say, or leave it empty. Click a word under the box to change the model, the project or the permissions. The chat starts in that project's folder. Press <kbd>Return</kbd> to send, <kbd>Shift</kbd><kbd>Return</kbd> for a new line and <kbd>Esc</kbd> to cancel.

You stay in the note. The agent stands beside its to-do, joined to it by a line while it works, and says what it is doing. In a narrow window or split it moves into the left margin, and its name follows the to-do.

| Badge | What it means |
| --- | --- |
| Filled, with a line | Working |
| Question mark, with a line | It asks you something |
| Outline with a tick | Done, and you haven't read the answer |
| Grey | Done and read |
| Red | Stopped with an error |

A question with one choice to make opens under the to-do. Click your choice there, or click **Open chat** to write something else.

When the agent is done, click it to read its answer under the to-do. Click again to close it. A long answer goes on in the chat. Clicking an agent that is still working opens the chat beside the note, and so does **Open chat**, even after closing the chat or restarting Diri.

Click the note title in the first message to go back to the to-do. If the title was left out or the message changed, click the note icon beside the message instead.

You decide when to tick the box. Ticking it hides the agent, and **Open chat** is there when you hover.

If delivery is unconfirmed, check history before starting another chat. To remove the link, hold <kbd>Option</kbd> (<kbd>Alt</kbd> on Linux and Windows) and click the agent. The chat goes on, and <kbd>⌘</kbd><kbd>Z</kbd> brings the link back.

Moving or editing a to-do keeps its link. Copies start without one. When an agent rewrites the note or you save it from the phone, to-dos that are still there keep their links. A to-do loses its link if its text is replaced, or if it has the same text as another one and their number changed. Older Diri versions can also drop links when saving. The chats stay in history.

Dimmed lines aren't part of the message. The agent can still use the tools and files allowed by its permissions.

## Work on a note with agents

Agents started in Diri can find, read and edit your notes. Use the note's title:

```text
Read the note "Storefront launch", do the first open to-do, and tick it off when the tests pass.
```

Edits appear in the open note as the agent makes them. Agents can add to a note, change or delete single blocks, or rewrite all of it. If an agent should only read the note, say so.

To give an agent a file, drop it into the note. Diri inserts its path.

## Close and find notes

<kbd>⌘</kbd><kbd>W</kbd> closes a note and keeps it. To open it again, press <kbd>⌘</kbd><kbd>K</kbd> and type its title. <kbd>⌘</kbd><kbd>⇧</kbd><kbd>T</kbd> reopens the last thing you closed. An untitled note with nothing in it isn't kept.

## Where notes live

Notes stay on this Mac, in `~/.diri-odin/notes/` in your home folder, with one file per note. An agent that reads a note sends its text to that agent's provider, as it does with any file it reads.

You can read and edit the same notes in the [iPhone app](/docs/iphone/) while it's connected to your Mac.
