# Run Claude Code in parallel

> Run several Claude Code sessions side by side in Diri, as chats or in terminals. How to install it, start it, and see when one needs you.

You can use Claude Code in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the `claude` you installed and the account you signed in to.

| | |
| --- | --- |
| Chat in Diri | Yes, as **Claude** in the model picker |
| Command Diri looks for | `claude` |
| Status in a terminal | Working, done, and when it needs you |
| Models | The ones your installed version offers, with a reasoning setting where the model has one |
| Permission modes | Full access, Auto, Ask first and Plan |
| Can start other agents | Yes, from chats and terminals |
| Remote machines | Chats and terminals |

## Set up

1. Install Claude Code:

```sh
curl -fsSL https://claude.ai/install.sh | bash
```

2. Run `claude` and sign in with a Claude or Anthropic Console account.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Claude Code by itself. There is nothing to turn on.

## Start Claude Code

### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **Claude** in the model picker. Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.

### In a terminal

Press <kbd>⌘</kbd><kbd>N</kbd> and click **Claude Code** under the message box. If you don’t see it, look under **More**.

## Let it start others

Claude chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.

## Questions

### Does Diri need its own Claude Code account?

No. Claude Code uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Claude Code keeps working. Open Diri again and the session is where you left it. Press <kbd>⌘</kbd><kbd>Y</kbd> for older Claude Code conversations, including ones you had outside Diri.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Claude Code run on another machine?

Yes. Connect a machine you can reach over SSH and pick it when you start the session. Claude Code has to be installed and signed in there. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [Amp](/agents/amp/) · [All agents](/agents/)
