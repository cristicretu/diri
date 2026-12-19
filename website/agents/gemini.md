# Run Gemini CLI in parallel

> Run several Gemini CLI sessions side by side in Diri, as chats or in terminals. How to install it, start it, and see when one needs you.

You can use Gemini CLI in Diri in two ways: as a chat, or in a terminal with its own interface. Both run the `gemini` you installed and the account you signed in to.

Google has two command-line agents, and Diri works with both. The **Gemini** entry in the model picker, and the Gemini terminal button, run [Antigravity](/agents/antigravity/) (`agy`). **Gemini CLI** (`gemini`) is a separate entry among the other agents, and is what this page covers.

| | |
| --- | --- |
| Chat in Diri | Yes, as **Gemini CLI** in the model picker |
| Command Diri looks for | `gemini` |
| Status in a terminal | Working, done, and when it needs you |
| Models | The one set in Gemini CLI itself |
| Permission modes | Full access and Plan. Auto works the same as Full access, and Ask first works the same as Plan |
| Can start other agents | Yes, from a chat |
| Remote machines | Terminals only |

## Set up

1. Install Gemini CLI (it needs Node.js):

```sh
npm install -g @google/gemini-cli
```

2. Run `gemini` and pick one of the sign-in methods it offers.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Gemini CLI by itself. There is nothing to turn on.

## Start Gemini CLI

### In a chat

Press <kbd>⌘</kbd><kbd>N</kbd>, pick a project, and choose **Gemini CLI** in the model picker, where its logo stands beside the model’s name. It appears there once `gemini` is installed. Type what you want done and press <kbd>↩</kbd>. Choose **New worktree** first if it should work on its own copy of the project.

### In a terminal

The Gemini button starts `agy`. To use Gemini CLI in a terminal, open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `gemini`.

## Let it start others

Gemini CLI chats can open more sessions, wait for them and read their answers. Ask in plain words:

> Split this into three parts. Make a worktree for each and start an agent in it. Wait for them, then tell me what changed.

The new sessions sit under the one that started them in the sidebar. [MCP server](/docs/mcp/) lists what else agents can do.

## Questions

### Does Diri need its own Gemini CLI account?

No. Gemini CLI uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Gemini CLI keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Gemini CLI run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Gemini CLI installed. Chats with Gemini CLI run on your Mac only. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [Amp](/agents/amp/) · [All agents](/agents/)
