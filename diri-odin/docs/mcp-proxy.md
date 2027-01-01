# Shared MCP servers

One list of MCP servers in Diri, used by every agent Diri starts. The daemon is the proxy: agents
connect to Diri, Diri keeps one connection per server and holds the credentials.

## Pieces

| File | What it does |
| --- | --- |
| `src/mcpx_config.odin` | The list (`mcp-servers.json`), secrets (`mcp-secrets.json`), presets, slugs, import from Claude Code (including plugins & project configs), Codex, Cursor, OpenCode, Gemini / Antigravity and Claude Desktop |
| `src/mcpx_service.odin` | Daemon state (`g_mcpx`), the `mcpx_*` ops, the state event for the app, session tokens |
| `src/mcpx_gateway.odin` | The localhost HTTP endpoint agents talk to, and the OAuth callback |
| `src/mcpx_upstream.odin` | One connection per server: Streamable HTTP, older HTTP+SSE, local stdio (with enriched PATH lookup) |
| `src/mcpx_oauth.odin` | Sign-in: discovery, dynamic registration, pre-registered client + fixed loopback callback port (e.g. Slack), PKCE, refresh |
| `src/mcpx_http.odin` | Streaming HTTP client (`diri_http_stream`: NSURLSession, WinHTTP, libcurl) and the SSE parser |
| `src/mcpx_late.odin` | `diri_mcp_tools` and `diri_mcp_call`: servers added while an agent is running |
| `src/mcpx_inject.odin` | What each agent gets at launch, and the `--mcp-proxy` stdio bridge |
| `src/mcpx_settings.odin` | Settings > MCP servers |
| `src/mcpx_palette.odin` | `/mcp` quick-connect palette in any chat composer |

All files live in the Diri data folder. Every one is written `0600` through `diri_atomic_write_file`.
The list holds no secrets. Header values, env values and tokens are only in `mcp-secrets.json`.

## Gateway

- It runs only in the home daemon (`is_owner_daemon`), and only once at least one server exists.
- It listens on `127.0.0.1` and stores its port in `mcp-gateway.json`. A restart rebinds the same
  port, so agents that are already running keep working.
- Routes:
  - `POST /mcp/<slug>` serves one server.
  - `POST /mcp` serves the compact pair (see below).
  - `GET /oauth/callback` finishes a sign-in.
- Every request needs `Authorization: Bearer dmcp1.<session>.<hmac>`. The HMAC is SHA-256 under
  `mcp-gateway.key`, which is 32 random bytes. The token names the Diri session, so each tool call
  is credited to that session.
- Requests are refused when they carry an `Origin` header, a `Host` other than the loopback
  address, or come from a non-loopback peer. This blocks DNS rebinding and browser pages.
- Numbers are passed on as they came. `-32601` written back as `-32601.0` makes Gemini's client
  drop the server without a word, so parse with `parse_integers` before `mcpx_raw`.
- `server/discover` is answered by the gateway with "method not found", so newer clients go on to
  `initialize`.
- Agents keep several connections open per server. With 64 or more open, each closes after its
  answer. At 1,024, new ones wait for a place; a local connection is never dropped for being one too many.
- Responses are plain JSON. The gateway does not keep sessions of its own (`Mcp-Session-Id` is not
  issued).

## Upstream connections

- There is one `Mcpx_Up` per server, shared by every agent. Requests are multiplexed by rewriting
  ids.
- Streamable HTTP is tried first. A URL ending in `/sse`, or a protocol error on `initialize`,
  falls back to the older HTTP+SSE transport.
- If a `404` arrives while a session id is held, Diri resets the session, says hello again, and
  retries once.
- A `401` or `403` on an OAuth server triggers one refresh and one retry. At most one refresh runs
  at a time, and it is skipped if the same server refreshed within the last 10 s.
- `tools/list` is cached, pages included. `notifications/tools/list_changed` clears the cache.
- Local servers:
  - They start on the first request, with `cwd = HOME`.
  - Their environment is Diri's, minus its session variables, plus the server's secret env.
  - They stop after 10 minutes without use.
- Requests from the server back to Diri:
  - `ping` and `roots/list` are answered.
  - `elicitation/create` is declined.
  - Anything else gets "method not found".

## Sign-in

1. Discovery:
   - First, an unauthenticated `initialize` asks for `WWW-Authenticate`
     (`resource_metadata`, `scope`).
   - Then protected-resource metadata.
   - Then RFC 8414 and OpenID metadata.
   - If all of those fail, `/authorize`, `/token` and `/register` on the origin.
2. Client:
   - A preregistered `client_id` is used if one is set.
   - Otherwise Diri uses dynamic registration (public client, `none` auth).
   - Registered clients are stored by issuer plus redirect URI, so a second workspace of the same
     server reuses the same client.
3. Browser:
   - The app opens the authorize URL. It carries S256 PKCE, `state` and `resource`.
   - The provider redirects back to `http://127.0.0.1:<port>/oauth/callback`.
   - Flows expire after 15 minutes.
4. Tokens are stored in `mcp-secrets.json`. They are refreshed when they are 60 s from expiry, and
   cleared when a refresh gets a 4xx answer.

Two workspaces of one server are two list entries with the same URL and different names, for
example "Slack — Team A" and "Slack — Team B". Each has its own sign-in and its own slug
(`slack-team-a`, `slack-team-b`), so agents see them as separate servers.

## What agents get

The code is in `mcp_inject_env_and_args`. Agents' own config files are never written. Diri only
reads them, to offer the import.

| Agent | How |
| --- | --- |
| Claude | HTTP entries in the `--mcp-config` file (`0600`), each with an `Authorization` header. "Only Diri's servers" adds `--strict-mcp-config` |
| Codex | `-c mcp_servers.<slug>.url=…` and `bearer_token_env_var="DIRI_MCP_TOKEN"`. The token goes in the environment, never in argv. "Only Diri's servers" adds `enabled=false` for each server in the person's Codex config, for that run only |
| OpenCode | `remote` entries in `OPENCODE_CONFIG_CONTENT` |
| Pi, Cursor, agy, others with a JSON config | stdio entries running `diri-odin --mcp-proxy <slug>`, with the token in the entry's env |

These apply to TUIs and to GUI chats alike. A chat's Codex app-server gets the token through
`/usr/bin/env`.

## Servers from plugins

A plugin that is on can bring servers (`docs/plugins.md`). `mcpx_plugin_servers_apply` in
`src/mcpx_config.odin` keeps them in the same list, each with a `plugin` field such as
`"release-flow/tracker"`. When the plugin is turned off they stay in the file, off and out of sight,
with their sign-ins. When it is removed they go, and their secrets with them.

## Agents managing the list

Diri's own MCP server, the one every agent already gets, has three tools in `src/mcpx_ask.odin`.
They let an agent act on "connect to Slack". They are kept short because the whole Diri tool list
has a token budget (`test_mcp_prefix_is_stable_and_small`), and these three bring it to the
limit.

| Tool | What it does |
| --- | --- |
| `diri_mcp_servers_list` | Lists servers with name, id, status in words, tool count, URL or command name, and the presets. Read-only, no prompt |
| `diri_mcp_server_add` | Adds a server from a preset, a URL or a local command. Use a name for a second workspace, e.g. "Slack — Team B" |
| `diri_mcp_server_change` | `sign_in` opens the provider's page in the browser through the app, and `wait_s` waits until it is done. `rename`, `on`, `off` and `remove` each make one change |

How changes are approved:

- Every action except listing and `sign_in` waits for the person. The window shows one Allow / Deny dialog that names
  the exact change and the session that asked.
  - For a local server the dialog shows the full command line, because it runs code.
  - Esc denies. Return does nothing, so text being typed can't approve the change.
  - Clicks in the first 400 ms after the dialog appears are ignored.
- If Diri's window isn't open, the tool says so and nothing changes.
- If the agent stops waiting, its question is withdrawn.
- After an add with a browser sign-in, the sign-in page opens by itself.

What agents never see:

- The tools never return a token, a header value or an environment value.
- The list leaves out command arguments, because they may hold keys.

Daemon side:

- The ops are `mcpx_tool` (from the MCP process) and `mcpx_answer` (from the app).
- The direct `mcpx_upsert`, `mcpx_delete` and similar ops are accepted only from a client that
  said `hello`, which is the app. An agent with the socket can't skip the question with the
  ordinary ops. Agents run as the same user, so this raises the bar but is not a hard boundary.

Who sees a new server:

- In compact mode, running agents see it at once through `find_tools` and `call_tool`.
- Otherwise chats in Diri get it with their next message, since each turn starts the agent with the
  current list.
- An agent that is already running (a terminal, or a turn in progress) uses `diri_mcp_tools` and
  `diri_mcp_call` on Diri's own server, which every agent has from the start. They are
  `find_tools` and `call_tool` under other names. Agents hold one URL per server, so a new server
  is a new endpoint, and a `tools/list_changed` on one they already hold would not add it.

## Compact mode

"Search tools instead of listing them" replaces every server with one entry, `diri-tools`, which
has two tools:

- `find_tools {query, server?}` returns matching tools. It includes schemas when there are at most
  8 hits, and returns at most 40 hits.
- `call_tool {server, name, arguments}` runs a tool.

This keeps an agent's context small no matter how many servers are listed.

## `/mcp` quick-connect and Settings

- Typing `/mcp` (or `/mcp <query>`, `/mcp connect <name>`, `/mcp connect all`, `/mcp https://…`) in
  any chat composer opens the MCP quick-connect palette without leaving the conversation. `/mcp` is
  always offered in the composer's `/` menu for every agent.
- From the palette you can sign in, toggle, retry, connect individual servers discovered in other
  tools (Claude Code, Claude plugins, Codex, Cursor, OpenCode, Gemini / Antigravity, Claude
  Desktop), connect presets (Slack, Linear, Notion, GitHub, Sentry, Vercel, PostHog, Peach), or
  paste any URL or command to add and connect it immediately.
- **Connect all** / **Sign in to all** connects local, header, and open remote servers in parallel
  in the background and chains every OAuth sign-in in a single browser tab via `302` callback
  redirects.
- Settings > MCP servers holds the full list, row menu (Rename, Sign out, Remove), "Only Diri's
  servers", and compact mode.

Tool calls are recorded per session: server, tool, duration and outcome. The last 64 calls are
part of the state event.

## Tests

`src/mcpx_tests.odin` runs against `src/testdata/fake_mcp_server.py`, a fake MCP server for each
transport, with a fake OAuth provider. Each test uses a scratch data folder and HOME. The
end-to-end test covers:

- token and origin checks over real HTTP;
- one upstream `initialize` for many agents;
- recovery after the server forgets the session;
- `list_changed`;
- elicitation decline;
- HTTP+SSE and stdio servers;
- idle stop and restart;
- two sign-ins to one OAuth server (two users, one registration);
- refresh after expiry;
- the compact pair;
- sign-out, off and remove;
- no secrets in the app's state event.

Other tests cover file modes, token forgery, SSE parsing, the PKCE vector, import parsing, and
each agent's launch format.

## Not done yet

- **Windows**: the gateway does not listen there yet. `phone_listen` is a stub on Windows, so no
  servers are injected.
- **Elicitation and sampling**: questions from servers are declined. They should appear as an
  approval in the chat, the way `ask_user` does.
- **Live tool-list updates to agents**: a server's tools join an agent's own list only after it
  reconnects. Until then `diri_mcp_tools` and `diri_mcp_call` reach them.
  The gateway sends no SSE stream down to agents.
- **MCP Apps** (`ui://` resources) are not done.
- **Bridge**: the stdio bridge sends one request at a time.
- **Secrets**: agents run as the same user, so `0600` keeps tokens out of their config and argv
  but not out of reach of a determined agent. A keychain store would be the next step.
- **Activity**: Settings shows when each server was last used. The individual calls are recorded
  but not yet drawn in the session's activity view.
- **Untested against a live daemon**: the Settings page was rendered from made-up daemon events,
  so the app-to-daemon ops (sign in, add, import, rename, switches) have not been run end to end.
