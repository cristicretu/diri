# Diri

> Native desktop app for macOS, Linux, and Windows—with an iPhone companion app over Tailscale—that runs 21 coding agents side by side in chats and real terminals on your own accounts. Free and open source (Apache-2.0), with no Diri account and no hosted relay.

## Platforms and availability

- **macOS:** macOS 14 or newer (Apple Silicon and Intel)
- **Linux:** glibc 2.35+ binaries and Nix flake
- **Windows:** Windows 10 and 11 (code-signed via SignPath Foundation)
- **iPhone:** TestFlight beta connecting directly to your machine over Tailscale
- **UI languages:** English (`en`), Spanish (`es`), Chinese (`zh`), Japanese (`ja`), and Korean (`ko`)
- **License and privacy:** Free and open source under `Apache-2.0`. No Diri account and no hosted relay—agents run locally with the CLIs and accounts you already use.

## Install

```sh
# macOS (Homebrew)
brew install --cask diri

# Linux or macOS (Nix)
nix run github:cristicretu/diri
```

Direct installers for macOS, Linux, and Windows are published on [GitHub Releases](https://github.com/cristicretu/diri/releases). See [Install Diri](https://diri.sh/docs/install.md) for details.

## Capabilities

- **Chats and real terminals side by side:** Use structured chat panes or full terminal interfaces in the same window.
- **21 coding agents:** Run Claude Code, Codex, Gemini CLI, OpenCode, Copilot CLI, Cursor, and 15 more ([all supported agents](https://diri.sh/agents/index.md)).
- **Second opinions in chat:** Mention `@Codex` (or another agent) inside a conversation to review or cross-check work.
- **Sessions survive restarts and crashes:** Quit or update Diri without stopping running agents; interrupted turns auto-resume after a crash.
- **Git worktrees and inline diff comments:** Give parallel sessions isolated branches, comment on lines in the diff, and track pull requests.
- **Agent teams over MCP:** Built-in MCP server lets agents open sessions, wait for children, share notes, and coordinate work.
- **Schedules and event triggers:** Run agents on a schedule or when events arrive from Slack, GitHub, Linear, Sentry, or Vercel.
- **SSH remote hosts:** Run chats and terminals on remote macOS, Linux, and Windows machines over SSH.
- **iPhone companion over Tailscale:** Follow active sessions, answer approvals, start work, and read notes away from the desk.
- **Plugins:** Extend Diri with custom tabs, skills, and MCP servers.

## Measured performance (Apple M4 Max)

- **Open to first frame:** 80 ms
- **Memory at rest:** 114.5 MB GUI (138.0 MB including daemon)
- **Per extra thread:** 0.73 MB
- **Frame rate:** 120 fps
- **Idle CPU:** 0.144%

Full methodology and measurements: [Benchmarks](https://diri.sh/docs/benchmarks.md).

## Links and machine-readable endpoints

- [Documentation](https://diri.sh/docs/index.md)
- [Supported agents](https://diri.sh/agents/index.md)
- [Guides](https://diri.sh/guides/)
- [What's new](https://diri.sh/whats-new/index.md)
- [llms.txt](https://diri.sh/llms.txt) — curated index of docs, agents, and releases
- [llms-full.txt](https://diri.sh/llms-full.txt) — concatenated Diri 2.0 documentation
- [Docs MCP server](https://diri.sh/mcp) — read-only Streamable HTTP MCP endpoint
- [MCP Server Card](https://diri.sh/.well-known/mcp/server-card.json) — machine-readable MCP server metadata
- [Source code](https://github.com/cristicretu/diri) — Apache-2.0
