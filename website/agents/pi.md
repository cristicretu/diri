# Run Pi in parallel

> Run several Pi sessions side by side in Diri, in terminals. How to install it, start it, and see when one is done.

Pi runs in a terminal in Diri, with its own interface. Diri starts the `pi` you installed and uses the account you signed in to.

| | |
| --- | --- |
| Chat in Diri | No. Run it in a terminal |
| Command Diri looks for | `pi` |
| Status in a terminal | Working and done. Diri can’t tell when it is waiting for you |
| Can start other agents | No. Chats with other agents can start Pi for you |
| Remote machines | Terminals only |

## Set up

1. Install Pi with the [official guide](https://github.com/earendil-works/pi).
2. [Install Diri](/docs/install/) if you haven’t.

Diri finds Pi by itself. There is nothing to turn on.

## Start Pi

### In a terminal

Press <kbd>⌘</kbd><kbd>N</kbd> and click **Pi** under the message box. If you don’t see it, look under **More**.

## Questions

### Does Diri need its own Pi account?

No. Pi uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Pi keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Pi run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Pi installed. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Amp](/agents/amp/) · [All agents](/agents/)
