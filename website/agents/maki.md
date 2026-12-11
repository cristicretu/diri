# Run Maki in parallel

> Run several Maki sessions side by side in Diri, in terminals. How to install it, start it, and see when one needs you.

Maki runs in a terminal in Diri, with its own interface. Diri starts the `maki` you installed and uses the account you signed in to.

| | |
| --- | --- |
| Chat in Diri | No. Run it in a terminal |
| Command Diri looks for | `maki` |
| Status in a terminal | Working, done, and when it needs you |
| Can start other agents | No. Another agent can start a terminal for you and run it there |
| Remote machines | Terminals only |

## Set up

1. Install Maki with the [official guide](https://github.com/tontinton/maki#installation).
2. Set an API key for a provider it supports. With OpenAI you can run `maki auth login openai`.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Maki by itself. There is nothing to turn on.

## Start Maki

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `maki`. Diri recognises Maki and shows its status in the sidebar.

## Questions

### Does Diri need its own Maki account?

No. Maki uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Maki keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Maki run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Maki installed. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [All agents](/agents/)
