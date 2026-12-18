# Diri Odin Local CLI and API (v1)

`diri-odin` exposes a unified local CLI that talks to the running Diri daemon over its local Unix domain socket (`~/.diri-odin/daemon.sock`) and reuses the same daemon operations and MCP tool logic used by the desktop app and agents.

All existing flags (`--agent-defaults`, `--schedule`, `--open-session`, `--daemon`, `--mcp`, `--tui`, etc.) remain unchanged.

## Output and authentication

- Pass `--json` (or `--format json`) to any command for a versioned JSON envelope:
  - Success: `{"cli_version":1,"ok":true,"data":...}`
  - Failure: `{"cli_version":1,"ok":false,"error":"..."}`
- Without `--json`, commands print concise plain text.
- Global options:
  - `--sock <path>` (or `DIRI_SOCKET`): override the daemon socket path.
  - `--caller <session_id>` (or `DIRI_SESSION_ID`): set the calling session identity.
- Local socket security:
  - The daemon binds its Unix socket with mode `0600` inside a `0700` directory and verifies peer UID on `accept()` (`getpeereid` on macOS, `SO_PEERCRED` on Linux).
  - The CLI verifies socket ownership (`uid == geteuid()`, no group/other permissions) before connecting.

## Commands

### Sessions
```sh
diri-odin session list [--project <name>] [--parent <id>] [--running] [--archived]
diri-odin session open [--kind chat|claude|codex|...] [--model <id>] [--effort <lvl>] [--cwd <dir>] [--title <t>] [--prompt <text>] [--parent <id>] [--worktree] [--branch <br>] [--base <br>] [--split left|right|bottom] [--team <id>] [--role lead|worker|reviewer|tester]
diri-odin session read <session_id> [--last <n>] [--steps] [--max-chars <n>]
diri-odin session send <session_id> <prompt> [--model <id>] [--effort <lvl>]
diri-odin session wait <session_id> [--timeout <secs>] [--poll-ms <ms>]
diri-odin session close <session_id> [--force]
diri-odin session stop <session_id>
diri-odin session tag <@agent> <prompt> [--parent <id>] [--cwd <dir>] [--split <dir>] [--wait]
diri-odin session whoami
diri-odin session children [parent_id]
diri-odin session report <summary> [--status update|done|blocked|failed] [--details <text>] [--parent <id>]
diri-odin session restore [<thread_id>] [--parked | --focus]
```

### Layout and tabs
```sh
diri-odin layout split <left|right|bottom> [--session <id>] [--target <id>] [--kind <k>] [--cwd <dir>]
diri-odin layout tab <browser|note> [--url <url>] [--note-id <id>] [--title <t>] [--split <dir>] [--target <id>]
diri-odin layout status
```

### Worktrees and per-worktree scripts
Per-worktree scripts (`setup`, `run`, `test`, `auto_setup`) are read from `<worktree>/.diri/worktree.json`, `<repo>/.diri/worktree.json`, or user overrides in `~/.diri-odin/worktree-scripts.json` (schema `version: 1`).

```sh
diri-odin worktree list [--repo <path>]
diri-odin worktree create <repo> [--base <branch>] [--branch <name>] [--run-setup]
diri-odin worktree remove <path> [--force]
diri-odin worktree status [<path>] [--session <id>]
diri-odin worktree scripts show [<path>]
diri-odin worktree scripts set --cwd <path> [--setup <cmd>] [--run <cmd>] [--test <cmd>] [--auto-setup true|false]
diri-odin worktree scripts run <setup|run|test> [--cwd <path>] [--terminal] [--command <cmd>]
```

### Review and diff comments
Diff comments and worktree review status (`pending`, `in_review`, `changes_requested`, `approved`, `merged`) are stored together in `~/.diri-odin/diff-comments/<key>.json` (additive `version: 1`).

```sh
diri-odin review list [--session <id>] [--cwd <path>] [--unsent]
diri-odin review add --path <file> --line <start[-end]> --text <comment> [--side new|old] [--snippet <code>] [--session <id>] [--cwd <path>]
diri-odin review remove <index> [--session <id>] [--cwd <path>]
diri-odin review prompt [--scope <label>] [--session <id>] [--cwd <path>] [--send]
diri-odin review status [--session <id>] [--cwd <path>] [--set <status>]
```

### Browser and notes
```sh
diri-odin browser open <url> [--split right|left|bottom|none] [--title <title>] [--target <session_id>]
diri-odin note list [--project <path>]
diri-odin note read <note_id>
diri-odin note create <title> [--markdown <md>] [--project <path>] [--split right|left|bottom|tab|none]
diri-odin note append <note_id> --markdown <md>
diri-odin note replace <note_id> --markdown <md> [--title <title>]
```

### Automations (schedules, events, routes, issue/PR presets)
```sh
diri-odin automation schedules [list | add ... | delete <id>]
diri-odin automation sources [list | connect --kind folder|git --path <dir> [--pattern <glob>]]
diri-odin automation routes [list | create --source <s> --event <e> [--project <dir>] [--agent <m>] [--prompt <tpl>] | delete <id> | runs [<route_id>]]
diri-odin automation events [log | replay <log_id>]
diri-odin automation preset <pr-review|pr-comments|issue-triage|linear-triage|ci-fix> [--project <dir>] [--agent <model>] [--source <name>]
```

### Artifacts and previews
Published artifacts live in `~/.diri-odin/artifacts.json` (`version: 1`) and appear in the workspace inspector and Phone/Remote API (`GET /api/session/<id>/artifacts`, `GET /api/artifacts/<id>`, `GET /api/session/<id>/review`).

```sh
diri-odin artifact list [--session <id>] [--team <id>]
diri-odin artifact publish --title <title> (--path <file> | --url <url> | --content <text>) [--kind file|url|markdown|html|preview|diff] [--session <id>] [--team <id>]
diri-odin artifact show <artifact_id>
diri-odin artifact remove <artifact_id>
diri-odin preview list <session_id>
```

### Team workflow
Teams are persisted in `~/.diri-odin/teams.json` (`version: 1`) and linked additively via `team_id`, `team_role`, and `owned_worktree` on daemon threads. Agents can also call the `diri_team` MCP tool.

```sh
diri-odin team list [--status active|done|all]
diri-odin team create <name> [--lead <session_id>] [--goal <text>] [--cwd <dir>]
diri-odin team status <team_id>
diri-odin team assign <team_id> --session <id> --role <lead|worker|reviewer|tester> [--worktree <path>] [--branch <br>] [--task <desc>]
diri-odin team spawn <team_id> --role <worker|reviewer|tester> --prompt <text> [--worktree] [--branch <br>] [--base <br>]
diri-odin team handoff <team_id> --key <key> --value <text> [--from <session_id>]
diri-odin team memory <team_id>
diri-odin team complete <team_id> [--status done|failed|cancelled] [--summary <text>]
```

### Lifecycle hooks and agent wrappers
Hooks are persisted in `~/.diri-odin/hooks.json` (`version: 1`) and match lifecycle events (`session.*`, `worktree.*`, `team.*`, `review.*`, `artifact.published`).

```sh
diri-odin hook list
diri-odin hook register <name> --event <pattern> --command <cmd> [--cwd <dir>] [--timeout-ms <ms>]
diri-odin hook remove <id>
diri-odin hook test <event> [--payload <json>]
diri-odin hook wrappers
```
