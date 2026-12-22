---
title: Supported agents
description: Which coding agents you can chat with in Diri, which run in a terminal, how to install each one, and what each supports.
lead: Diri runs the agent programs you have installed, with the accounts you signed in to. You can chat with many of them, and run any of them in a terminal.
---
## Claude, Codex and Gemini

These three have the most complete chats. You choose the model and how much it should reason, and they can stop to ask before they act.

| Agent | Command | Install |
| --- | --- | --- |
| [Claude](/agents/claude-code/) | `claude` | [Anthropic’s guide](https://docs.anthropic.com/en/docs/claude-code/getting-started) |
| [Codex](/agents/codex/) | `codex` | [OpenAI’s guide](https://developers.openai.com/codex/cli/) |
| [Gemini](/agents/antigravity/) | `agy` | [Google’s guide](https://antigravity.google/docs/cli/install/) |

Gemini chats use Antigravity, Google’s newer command-line agent. If you have Gemini CLI instead, it appears with the agents below.

The model list comes from the version you have installed, so updating the agent can bring new models.

## Other agents you can chat with

Once one of these is installed, its logo appears beside the model's name when you open the model picker. To hide one, turn it off in **Settings › Agents**.

| Agent | Command | Install |
| --- | --- | --- |
| [Cursor](/agents/cursor/) | `cursor-agent` | `curl https://cursor.com/install -fsS \| bash` |
| [OpenCode](/agents/opencode/) | `opencode` | `brew install sst/tap/opencode` |
| [Gemini CLI](/agents/gemini/) | `gemini` | `npm install -g @google/gemini-cli` |
| [Devin](/agents/devin/) | `devin` | `curl -fsSL https://cli.devin.ai/install.sh \| bash` |
| [Grok](/agents/grok/) | `grok` | `npm install -g @xai-official/grok` |
| Goose | `goose` | `brew install block-goose-cli` |
| [GitHub Copilot](/agents/copilot/) | `copilot` | `npm install -g @github/copilot` |
| [Kiro](/agents/kiro/) | `kiro-cli` | `curl -fsSL https://cli.kiro.dev/install \| bash` |
| Qwen Code | `qwen` | `npm install -g @qwen-code/qwen-code` |
| [Amp](/agents/amp/) | `amp-acp` | From the ACP registry |
| [Hermes](/agents/hermes/) | `hermes` | `curl -fsSL https://hermes-agent.nousresearch.com/install.sh \| bash` |
| [Kimi Code](/agents/kimi/) | `kimi` | `npm install -g @moonshot-ai/kimi-code` |
| Auggie | `auggie` | `npm install -g @augmentcode/auggie` |
| [Factory Droid](/agents/droid/) | `droid` | `npm install -g droid` |
| Mistral Vibe | `vibe-acp` | `uv tool install mistral-vibe` |
| [Kilo](/agents/kilo/) | `kilo` | `npm install -g @kilocode/cli` |

They use the model you set in the agent itself, and their chats run on your Mac only.

## Agents in a terminal

Press <kbd>⌘</kbd><kbd>N</kbd>. Claude Code, Codex, Pi, Gemini, OpenCode, Cursor and Amp have buttons under the message box. The ones you used last come first, and the rest are under **More**. The Gemini button starts `agy`.

For any other agent, open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type its command. Diri recognises [Aider](/agents/aider/), [Cline](/agents/cline/), Copilot, Devin, Droid, Gemini CLI, Grok, Hermes, Kilo, Kimi, Kiro, [Maki](/agents/maki/) and [Qoder](/agents/qoder/), and shows whether each is working, done or waiting for you. [Pi](/agents/pi/) shows only working and done.

An agent Diri doesn’t recognise still runs. The sidebar treats it like any other command.

When you quit an agent, its tab stays open as a shell in the same folder.

## What each one supports

| | Claude | Codex | Gemini | Other chats |
| --- | --- | --- | --- | --- |
| Choose the model in Diri | Yes | Yes | Yes | No |
| Full access | Yes | Yes | Yes | Yes |
| Auto | Yes | Yes | Same as Full access | Same as Full access |
| Ask first | Yes | Yes | Yes | Same as Plan |
| Plan | Yes | Yes | Yes | Yes |
| Chats on remote machines | Yes | Yes | Yes | No |
| Diri’s tools in chats | Yes | Yes | Yes | Yes |
| Diri’s tools in terminals | Yes | Yes | No | OpenCode only |

In Auto, Codex can change files in the project. Anything more, such as another folder or the network, goes to Codex’s own reviewer first, and what the reviewer blocks comes to you. Allow it and Codex tries again.

[Chats](/docs/chats/) explains the permission modes. In Plan, Diri refuses anything another agent asks permission for, but an agent that never asks isn’t stopped. On a remote machine, Codex and Gemini can’t stop to ask, so Ask first lets them read and change nothing.

## If Diri can’t find an agent

Diri looks in the usual install folders, such as `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`, and in your `PATH`. Check that the command in the table starts the agent in a terminal, then open the model picker again. Diri doesn’t install agents for you.
