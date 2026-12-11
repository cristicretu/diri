# Documentation

The user documentation lives at **[diri.sh/docs](https://diri.sh/docs/)**,
including the [MCP server](https://diri.sh/docs/1.0/mcp/) and
[`dirijor` CLI](https://diri.sh/docs/1.0/cli/) references. Its source is
[`website/docs-src`](../website/docs-src/). The files below are the
contributor-facing references.

## Use Diri

| Guide | Covers |
| :--- | :--- |
| [Getting started](GETTING_STARTED.md) | Install, launch your first agent, use worktrees, and connect an SSH host. |
| [Workflow guides](https://diri.sh/guides/) | Parallel agents in worktrees and persistent sessions over SSH. |
| [Keyboard shortcuts](KEYBOARD_SHORTCUTS.md) | Navigation, the command palette, and terminal input. |
| [Linux beta](https://github.com/cristicretu/diri/blob/v0.12.0/diri/LINUX.md) | Packages, source builds, graphics setup, and platform limits. |
| [iPhone companion](../ios/README.md) | Beta setup and builds for access through your Tailscale network. |
| [Support](../SUPPORT.md) | Troubleshooting, diagnostics, and bug reports. |
| [Security model](SECURITY-MODEL.md) | Process permissions and trust boundaries. |

## Build Diri

Start with [Contributing](../CONTRIBUTING.md) for local setup and review
expectations. The app is in [`diri-odin/`](../diri-odin/); its
[cut-over plan](../diri-odin/docs/cutover.md) covers how Diri 1.0 installs move
to it, and [Diri 1.0's updater](../diri-odin/docs/diri1-updater.md) the feeds
they still read.

### Diri 1.0

The Rust app was removed after 0.12.0. These references describe it, at the
`v0.12.0` tag:

| Reference | Covers |
| :--- | :--- |
| [Rust workspace guide](https://github.com/cristicretu/diri/blob/v0.12.0/diri/README.md) | Development builds and preview fixtures. |
| [Agent manifests](AGENT-MANIFESTS.md) | Launch commands, status rules, safe fixtures, and validation. |
| [Remote architecture](https://github.com/cristicretu/diri/blob/v0.12.0/diri/REMOTE_PORT.md) | The SSH transport, PTY Holders, and persistence guarantees. |
| [Remote nodes](https://github.com/cristicretu/diri/blob/v0.12.0/diri/NODE.md) | Optional enhanced node mode, fleet usage, and handoff. |
| [Packaging](https://github.com/cristicretu/diri/blob/v0.12.0/diri/PACKAGING.md) | App bundles, signing, and notarization. |
| [Performance](https://github.com/cristicretu/diri/blob/v0.12.0/diri/PERF.md) | Budgets and measurement. |
| [Rust migration record](https://github.com/cristicretu/diri/blob/v0.12.0/diri/PORT.md) | Historical context. |

## Project

[Roadmap](../ROADMAP.md) · [Governance](../GOVERNANCE.md) ·
[Code of Conduct](../CODE_OF_CONDUCT.md) · [Privacy](../PRIVACY.md) ·
[Security reporting](../SECURITY.md) · [Third-party licenses](third-party/README.md)
