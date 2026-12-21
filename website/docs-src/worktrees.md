---
title: Changes and branches
description: See what an agent changed, comment on lines, take a turn back, give a session its own copy of the project, and follow its pull request.
lead: Read what an agent changed next to the session, send it comments, and take a turn back.
---
These features need a project folder that uses Git.

## See what changed

Click the button at the top right of a session, then **Changes**. The button has a dot when there is something to look at. The Changes pane opens to the right of the session and refreshes when the agent finishes a run.

![The Changes pane with two files open, removed lines in red and added lines in green](shot:changes)

Pick what to compare at the top of the pane:

| Choice | Shows |
| --- | --- |
| **Last turn** | What changed since your last message. Chats only. |
| **Uncommitted** | Everything not committed yet, including new files. |
| **Branch** | Everything since the branch left `main`, committed or not. |

- **Split** puts old and new side by side. **Unified** shows one column.
- Click a file's header to fold it. Hover the header and click the copy button next to the name to copy the file's path.
- Drag over the code to select text, double-click a word, or drag over the line numbers to select whole lines. Press <kbd>⌘</kbd><kbd>C</kbd> to copy.
- Press <kbd>]</kbd> or <kbd>[</kbd> for the next or previous file, and <kbd>J</kbd> or <kbd>K</kbd> for the next or previous change.

Binary files and files over 1 MB are listed without their contents. Sessions on a remote host have no Changes pane.

## Stage part of your changes

In **Uncommitted**, each file has **Stage** and **Discard**. A file changed in several places has them for each place too. <kbd>S</kbd> stages the current file, and unstages it if it is already staged.

Once something is staged, choose **Staged** to see exactly what the next commit will contain, or **Unstaged** to see what it will leave out. **Discard** under **Unstaged** keeps what you have staged.

## Comment on lines

1. Hover a line and click the **+** next to it. To comment on several lines, drag the **+** down over them, or select them first and click the **+** at the end of the selection.
2. Type your comment and press <kbd>Return</kbd> to save it. With lines selected, <kbd>Return</kbd> also opens a comment.
3. Repeat for other lines.
4. Click the button that adds them to the prompt, such as **Add 2 comments to prompt**. They go into the session's message box with the file, line numbers and code.
5. Add anything else you want to say, and send.

## Undo a turn

Hover one of your messages in a chat and click **Revert to before this message**. Click it again within 3 seconds to confirm. The files and the conversation both go back to how they were just before you sent that message.

Revert works when the agent is idle. It leaves commits and branches alone, and it can't restore files that Git ignores.

> [!WARNING]
> Revert restores the whole project folder. Edits you or another session made there after that message are undone too.

Press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>T</kbd> to bring the old conversation back as its own session. The files stay reverted.

To undo one file, ask the agent to restore it, or use Git:

```sh
git restore src/cart.ts
```

This drops every uncommitted change in that file.

**Edit** and **Retry** on a message rewind the conversation and leave the files as they are. **Fork from here** starts a new session with the conversation up to that point, in the same folder.

## Work on a separate copy

Two sessions in one folder can overwrite each other's edits. To keep them apart, give one its own copy, which Git calls a worktree.

1. Press <kbd>⌘</kbd><kbd>T</kbd> and choose the project.
2. Click the branch next to the project name.
3. Choose **New worktree**, or a branch to start from.
4. Write your message and send it.

![The branch menu on the new session page, with Local, New worktree and the main branch](shot:new-branch)

The session starts on a new branch named `diri/`, then the project name and a short tag. Your own folder stays on its branch.

The copy starts from the last commit. Uncommitted changes don't come along, and neither do ignored files such as `.env` or installed packages. Ask the agent to install what it needs.

You can choose **New worktree** only for sessions on this Mac. On a [remote host](/docs/remote-hosts/), a session uses the folder that is already there.

### Remove a copy

Closing the session keeps its folder and branch, so no work is lost. Once you have merged or no longer need it, list the copies from your project folder and remove the one you are done with:

```sh
git worktree list
git worktree remove <path>
git branch -d <branch>
```

Git refuses to remove a copy that has uncommitted changes, and to delete a branch that isn't merged.

## Pull requests

Diri finds the pull request for a session's branch on GitHub. It uses GitHub's `gh` command, so [install it](https://cli.github.com) and run `gh auth login` once.

Click the button at the top right to see the pull request, its checks, its review state and whether it has conflicts. Click it to open it on GitHub. The button's dot turns red when a check fails.

If a branch has commits and no pull request, the same menu offers **Create PR**. It opens GitHub's page for a new pull request, so push the branch first. You can also ask the agent:

```text
Commit this, push the branch and open a pull request.
```

For a walkthrough, read [Review what changed](/guides/review-changes/).
