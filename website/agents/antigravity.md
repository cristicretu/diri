# Run Antigravity in parallel

> Run several Antigravity sessions side by side in Diri, as chats or in terminals. How to install it, start it, and see when one needs you.

You can use Antigravity in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the `agy` you installed and the account you signed in to.

Antigravity is Google's command-line agent. Diri uses it for Gemini chats, so it appears under the name Gemini in the app.

| | |
| --- | --- |
| Chat in Diri | Yes, as **Gemini** in the model picker |
| Command Diri looks for | `agy` |
| Status in a terminal | Working, done, and when it needs you |
| Models | The ones your installed version offers, with a reasoning setting where the model has one |
| Permission modes | Full access, Ask first and Plan. Auto works the same as Full access |
| Can start other agents | Yes, from a chat |
| Remote machines | Chats and terminals |

## Set up

1. Install Antigravity with the [official guide](https://antigravity.google/docs/cli/install/).
2. Run `agy` and sign in with Google.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Antigravity by itself. There is nothing to turn on.

## Start Antigravity

### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **Gemini** in the model picker. Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.

### In a terminal

Press <kbd>⌘</kbd><kbd>N</kbd> and click **Gemini** under the message box. If you don’t see it, look under **More**.

## Let it start others

Gemini chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.

## Questions

### Does Diri need its own Antigravity account?

No. Antigravity uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Antigravity keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Antigravity run on another machine?

Yes. Connect a machine you can reach over SSH and pick it when you start the session. Antigravity has to be installed and signed in there. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Gemini CLI](/agents/gemini/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [Amp](/agents/amp/) · [All agents](/agents/)
