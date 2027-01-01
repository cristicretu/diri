# Grok Build integration

Diri supports Grok Build natively (`Agent_Provider.Grok`) across local chats, remote SSH hosts, usage and plan limits, interactive approvals, and account switching, while remaining compatible with existing Cursor Agent (`cursor-agent`) installations and saved sessions.

## CLI detection and compatibility

Diri resolves the CLI in this order (`grok_find_cli` in `src/grok_build.odin`):

1. Custom binary path configured in **Settings › General › Agents › Grok Build** (`agent-defaults.json`).
2. `GROK_EXECUTABLE` environment variable.
3. Unified `grok` binary in `~/.local/bin`, `~/.grok/bin`, and `PATH`.
4. Legacy `cursor-agent` binary in `~/.local/bin`, `~/.cursor/bin`, and `PATH`.
5. Fallback `agent` binary in `~/.grok/bin` or `~/.cursor/bin`.

### Existing Cursor sessions and settings

- Threads saved with `acp:cursor`, `acp:cursor/<model>`, `acp:grok-build`, or `acp:grok-build/<model>` resolve automatically to the native `.Grok` provider and strip legacy prefixes.
- Existing `acp_sid` values on `acp:cursor` / `acp:grok-build` threads are resumed automatically via `thread_provider_sid` until the next turn writes `grok_sid`.
- Existing `disabled_acp` entries for `acp:cursor` or `acp:grok-build` in `agent-defaults.json` disable Grok Build unless an explicit `grok` config block is present.

## Models and reasoning

Diri does not hardcode a Grok Build model list. Models and supported reasoning levels are discovered live from the installed CLI and account (`models_probe_grok`):

1. Cursor/Grok models API (`GET https://api.cursor.com/v1/models`) when `CURSOR_API_KEY` or `~/.cursor/sdk/auth.json` is available.
2. Unified `grok --no-auto-update agent --no-leader stdio` or `cursor-agent acp` handshake (`session/new` `configOptions` / `availableModels` / `thought_level`).
3. CLI listing fallback (`grok models` or `cursor-agent --list-models`). Only the lines after "Available models" that are an ID count: the CLI also prints who is signed in.

`session/new` needs an absolute `cwd`; `grok` answers "Path is not absolute" to anything else.

When a model advertises effort variants (`model[effort=high]` or `model-high`), Diri collapses them into a single model row with a reasoning selector and maps the chosen effort back to the CLI's expected variant ID or ACP `thought_level` / `reasoning_effort` config option.

## Permissions

- **Local chats (ACP):** Full access (`yoloMode: true` / `agent`), Auto (`agent` with auto-approval), Ask first (`agent` — surfaces interactive `session/request_permission` approval cards in Diri), and Plan (`plan` — read-only). Diri also responds to Cursor ACP extension methods (`cursor/create_plan`, `cursor/update_todos`).
- **Remote chats and side chats (headless CLI):** Uses `grok -p --output-format streaming-json` (or `cursor-agent --print --output-format stream-json`). `grok` sends the reply as `text` and `thought` lines with a word or two in `data`, tools as ACP `tool_call` / `tool_call_update` fields, and `end` last. `src/testdata/grok_stream.jsonl` is a real turn.
- `grok` also follows the allow rules in Claude Code's settings (`grok inspect` lists them), so it may run an allowed tool in `Ask first` without asking.

## Usage, billed charges, and plan limits

- **Session context & tokens:** Local ACP sessions stream live token and context-window updates (`usage_update` and `turn_completed`); remote headless sessions parse `usage` objects from `streaming-json` / `stream-json` lines.
- **Usage & spend (`Settings › Usage`):**
  - Local Grok sessions under `$GROK_HOME/sessions/**/updates.jsonl` (`turn_completed` events) are scanned incrementally. When `costUsdTicks` (`10^10` ticks = `$1`) is present, it is recorded as **actual billed spend**; otherwise cost is estimated from token counts.
  - The unified CLI (2.0) writes `$GROK_HOME/agent-host/sessions/<id>/usage.json` instead. Diri reads those when it has no billed events for the account, which would count the same turns.
  - When authenticated with Cursor/Grok OAuth or `CURSOR_API_KEY`, Diri fetches billed usage events (`GetFilteredUsageEvents`) in the background into `~/.diri-odin/grok-billed-usage.json`.
  - The Usage dashboard distinguishes **actual billed charges** from **token-based estimates** (`Billed`, `Est. cost`, or `$X.XX billed · ~$Y.YY est.` when mixed, with `~` marking estimated rows).
- **Plan limits (Usage popover & Accounts):**
  - Queries Grok's billing proxy (`https://cli-chat-proxy.grok.com/v1/billing?format=credits`) when signed in with `$GROK_HOME/auth.json`, and falls back to Cursor's `GetCurrentPeriodUsage` (`Plan`, `Auto`, `API` windows) when using Cursor credentials.

## Accounts and remote auth sync

- Account profiles live under `~/.diri-odin/logins/grok/` and snapshot `$GROK_HOME/auth.json` (and `~/.cursor/sdk/auth.json` when present) using `0600` atomic writes.
- Adding an account runs `env GROK_HOME='<slot>' grok login` (or `cursor-agent login` when only the legacy CLI is installed) inside an isolated slot directory without overwriting the active sign-in.
- Switching profiles swaps `$GROK_HOME/auth.json` atomically after backing up any unsaved active credentials.
- Remote SSH hosts support per-host Grok account assignment and auth sync (`Sync_Auth` for `"grok"`).

## Known CLI and provider limitations

1. **Remote interactive Ask mode:** Headless `grok -p` / `cursor-agent -p` over SSH does not support interactive mid-turn permission prompts. On remote hosts, `Ask first` runs without `--always-approve`/`-f` (safe default), while `Full access` passes `--always-approve` (`grok`) or `-f` (`cursor-agent`) and `Plan` passes `--mode plan`.
2. **Legacy `cursor-agent` Keychain credentials on macOS:** Older `cursor-agent` builds that store OAuth tokens exclusively in the macOS Keychain (instead of `~/.grok/auth.json` or `~/.cursor/sdk/auth.json`) cannot be switched via file-based account slots or read for plan limits without `CURSOR_API_KEY` or the unified `grok` CLI.
3. **Live context window reporting:** Some `cursor-agent` / `grok` model routes omit `contextWindow` or `size` in streaming usage frames; when omitted, Diri shows token counts only when reported and hides the context meter rather than guessing a window size. Headless `grok` adds up every model call of a turn, so only a turn of one call says how full the context is.
4. **Live steering:** Grok Build ACP does not advertise mid-turn prompt steering; follow-up messages sent while a turn is active are queued until the turn completes.
5. **Billed usage and plan limit APIs:** Credit usage windows (`cli-chat-proxy.grok.com`) and billed usage events (`api2.cursor.sh`) require an active OAuth session or `CURSOR_API_KEY`; without credentials, Diri falls back to local session JSONL scanning and estimates when provider cost ticks are absent.
