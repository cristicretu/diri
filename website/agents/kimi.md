# Run Kimi in parallel

> Run several Kimi sessions side by side in Diri, as chats or in terminals. How to install it, start it, and see when one needs you.

You can use Kimi in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the Kimi programs you installed and the account you signed in to.

Chats look for a command called `kimi-code`. In a terminal, Diri recognises `kimi`.

| | |
| --- | --- |
| Chat in Diri | Yes, as **Kimi Code** in the model picker |
| Command Diri looks for | `kimi`, `kimi-code` for chats |
| Status in a terminal | Working, done, and when it needs you |
| Models | The one set in Kimi itself |
| Permission modes | Full access and Plan. Auto works the same as Full access, and Ask first works the same as Plan |
| Can start other agents | Yes, from a chat |
| Remote machines | Terminals only |

## Set up

1. Install Kimi:

```sh
npm install -g @moonshot-ai/kimi-code
```

2. Start Kimi in a terminal, then use `/login`.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Kimi by itself. There is nothing to turn on.

## Start Kimi

### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **Kimi Code** in the model picker, where its logo stands beside the model’s name. It appears there once `kimi-code` is installed. Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `kimi`. Diri recognises Kimi and shows its status in the sidebar.

## Let it start others

Kimi Code chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.

## Questions

### Does Diri need its own Kimi account?

No. Kimi uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Kimi keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Kimi run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Kimi installed. Chats with Kimi run on your Mac only. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [All agents](/agents/)
