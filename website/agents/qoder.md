# Run Qoder CLI in parallel

> Run several Qoder CLI sessions side by side in Diri, in terminals. How to install it, start it, and see when one needs you.

Qoder CLI runs in a terminal in Diri, with its own interface. Diri starts the `qodercli` you installed and uses the account you signed in to.

| | |
| --- | --- |
| Chat in Diri | No. Run it in a terminal |
| Command Diri looks for | `qodercli` |
| Status in a terminal | Working, done, and when it needs you |
| Can start other agents | No. Another agent can start a terminal for you and run it there |
| Remote machines | Terminals only |

## Set up

1. Install Qoder CLI with the [official guide](https://docs.qoder.com/en/cli/quick-start).
2. Run `qodercli`, then use `/login`.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Qoder CLI by itself. There is nothing to turn on.

## Start Qoder CLI

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `qodercli`. Diri recognises Qoder CLI and shows its status in the sidebar.

## Questions

### Does Diri need its own Qoder CLI account?

No. Qoder CLI uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Qoder CLI keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Qoder CLI run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Qoder CLI installed. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [All agents](/agents/)
