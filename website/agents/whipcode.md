# Run WhipCode in parallel

> Run WhipCode in a plain terminal in Diri on your Mac. How to install it and start it, and what Diri can and can’t show about it.

Diri 2.0 has no built-in support for WhipCode. You can run it in a plain terminal, where it works as it does anywhere else, but the sidebar doesn’t show when it needs you. If you want its status in the sidebar, use [Diri 1.0](/docs/1.0/agents/).

| | |
| --- | --- |
| Chat in Diri | No. Run it in a terminal |
| Command | `whipcode` |
| Status in a terminal | Not shown |
| Can start other agents | No. Another agent can start a terminal for you and run it there |
| Remote machines | Terminals only |

## Set up

1. Install WhipCode (it needs Python 3):

```sh
curl -fsSL https://raw.githubusercontent.com/context-labs/whip/main/install.sh | sh
```

2. Run `whipcode` and pick a provider, or run `whipcode auth`.
3. [Install Diri](/docs/install/) if you haven’t.


## Start WhipCode

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `whipcode`.

## Questions

### Does Diri need its own WhipCode account?

No. WhipCode uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

WhipCode keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can WhipCode run on another machine?

In a terminal, yes, on any machine you can reach over SSH with WhipCode installed. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [All agents](/agents/)
