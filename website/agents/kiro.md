# Run Kiro in parallel

> Run several Kiro sessions side by side in Diri, as chats or in terminals. How to install it, start it, and see when one needs you.

You can use Kiro in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the `kiro-cli` you installed and the account you signed in to.

| | |
| --- | --- |
| Chat in Diri | Yes, as **Kiro** in the model picker |
| Command Diri looks for | `kiro-cli` |
| Status in a terminal | Working, done, and when it needs you |
| Models | The one set in Kiro itself |
| Permission modes | Full access and Plan. Auto works the same as Full access, and Ask first works the same as Plan |
| Can start other agents | Yes, from a chat |
| Remote machines | Terminals only |

## Set up

1. Install Kiro:

```sh
curl -fsSL https://cli.kiro.dev/install | bash
```

2. Run `kiro-cli login`.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Kiro by itself. There is nothing to turn on.

## Start Kiro

### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **Kiro** in the model picker, where its logo stands beside the model’s name. It appears there once `kiro-cli` is installed. Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `kiro-cli`. Diri recognises Kiro and shows its status in the sidebar.

## Let it start others

Kiro chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.

## Questions

### Does Diri need its own Kiro account?

No. Kiro uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Kiro keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Kiro run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Kiro installed. Chats with Kiro run on your Mac only. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [All agents](/agents/)
