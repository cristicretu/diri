package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// MCP tools for Settings › Events, so an agent can connect event sources (Slack, GitHub, Linear,
// Sentry, Vercel, webhooks, folders, git repos, commands), wire up routes ("when X happens, start
// an agent"), and verify them end-to-end — including driving provider setup with Computer Use.
//
// Security boundaries:
// - Read tools (diri_list_event_sources, diri_list_routes, diri_list_route_runs) never return
//   stored tokens, secrets, or masked placeholders.
// - Write tools for sources never echo caller-supplied secrets/tokens in replies or errors.
//   Only freshly CSPRNG-generated secrets (github/webhook creation or rotate_secret) are returned
//   once so the agent can paste them into the provider.
// - Route tools never accept tokens or secrets (refused unread).
// - Tainted sessions (started by an untrusted external event) cannot connect, update, delete, or
//   test event sources.

EVENTS_MCP_TOOLS_JSON :: `{"name":"diri_list_event_sources","description":"List connected event sources, status, and webhook URLs.","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_list_routes","description":"List event routes: which events start which agent, in which project, with which prompt.","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_create_route","description":"Start an agent on a source event. Continues one session per chat, note, or PR. Supports messaging coding-chat guards (wake_word, allowed_chats/senders, self_chat_only, auto_reply).","inputSchema":{"type":"object","properties":{"source":{"type":"string","description":"Source name or kind."},"event":{"type":"string","description":"* allowed: app_mention, message.dm/group/mention/self, note.*, pull_request.opened, push, issue.*, git.commit, command.failed, *."},"filter":{"type":"array","items":{"type":"object","properties":{"field":{"type":"string","description":"text, sender, sender_id, channel, title, url, repo, action or payload path."},"op":{"type":"string","enum":["eq","neq","contains","prefix","exists"]},"value":{"type":"string"}},"required":["field","op"]}},"project":{"type":"string","description":"Project or folder."},"agent":{"type":"string","description":"Model ID or name."},"prompt":{"type":"string","description":"Template ({{text}}, {{sender}}, {{channel}}, {{title}}, {{url}})."},"sessions":{"type":"string","enum":["per_conversation","one_session"]},"name":{"type":"string"},"on":{"type":"boolean"},"wake_word":{"type":"string","description":"Leading wake prefix (e.g. @diri, @giga, @mention)."},"allowed_chats":{"type":"array","items":{"type":"string"},"description":"Canonical chat ID/JID allowlist."},"allowed_senders":{"type":"array","items":{"type":"string"},"description":"Canonical sender JID/phone/ID allowlist."},"self_chat_only":{"type":"boolean","description":"Only owner self-chat."},"owner_self_trust":{"type":"boolean","description":"Owner trust for is_from_me."},"auto_reply":{"type":"boolean","description":"Auto-reply strictly to origin chat."},"reply_prefix":{"type":"string","description":"Multi-agent reply tag (e.g. Giga)."},"max_bot_hops":{"type":"integer"},"max_per_min":{"type":"integer"},"debounce_ms":{"type":"integer"}},"required":["source","event"]}},` +
	`{"name":"diri_update_route","description":"Change a route: only passed fields. on toggles; filter:[] clears filter.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string"},"source":{"type":"string"},"event":{"type":"string"},"filter":{"type":"array","items":{"type":"object"}},"project":{"type":"string"},"agent":{"type":"string"},"prompt":{"type":"string"},"sessions":{"type":"string","enum":["per_conversation","one_session"]},"name":{"type":"string"},"on":{"type":"boolean"},"wake_word":{"type":"string"},"allowed_chats":{"type":"array","items":{"type":"string"}},"allowed_senders":{"type":"array","items":{"type":"string"}},"self_chat_only":{"type":"boolean"},"owner_self_trust":{"type":"boolean"},"auto_reply":{"type":"boolean"},"reply_prefix":{"type":"string"},"max_bot_hops":{"type":"integer"},"max_per_min":{"type":"integer"},"debounce_ms":{"type":"integer"}},"required":["route_id"]}},` +
	`{"name":"diri_delete_route","description":"Delete a route. Sessions it started stay.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string"}},"required":["route_id"]}},` +
	`{"name":"diri_list_route_runs","description":"Recent events a route took, newest first.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string"},"limit":{"type":"integer","description":"Default 10, max 50."}}}},` +
	`{"name":"diri_connect_source","description":"Connect or update an event source. Pass kind to add, or source to update. Guide: diri://events-setup.","inputSchema":{"type":"object","properties":{"kind":{"type":"string","enum":["slack","whatsapp","imessage","telegram","obsidian","github","linear","sentry","vercel","webhook","folder","git","command"]},"source":{"type":"string"},"name":{"type":"string"},"secret":{"type":"string"},"rotate_secret":{"type":"boolean"},"app_token":{"type":"string"},"bot_token":{"type":"string"},"api_token":{"type":"string"},"api_url":{"type":"string"},"open":{"type":"boolean"},"path":{"type":"string"},"pattern":{"type":"string"},"command":{"type":"string"},"interval_secs":{"type":"integer"},"on":{"type":"boolean"}}}},` +
	`{"name":"diri_test_event_source","description":"Send a synthetic test event from a source to verify its routes.","inputSchema":{"type":"object","properties":{"source":{"type":"string"}},"required":["source"]}},` +
	`{"name":"diri_delete_event_source","description":"Delete an event source; its routes stay.","inputSchema":{"type":"object","properties":{"source":{"type":"string"}},"required":["source"]}}`

EVENTS_SETUP_GUIDE :: `# Setting up Diri event sources & webhooks

Workflow:
1. Inspect existing sources and the local webhook port with diri_list_event_sources.
2. Connect the source with diri_connect_source (returns webhook_url, and generated_secret for github/webhook).
3. Configure the external provider (using Computer Use in the user's browser or provider CLI like gh).
4. If the provider issued a signing secret or Slack tokens, save them with diri_connect_source(source="<name>", ...).
5. Attach one or more routes with diri_create_route.
6. Verify with diri_test_event_source and check diri_list_event_sources / diri_events_log.

## Slack — Option A: Socket Mode (recommended, no public tunnel needed)
1. Open https://api.slack.com/apps?new_app=1 (e.g. with Computer Use).
2. Click "Create New App" -> "From a manifest" -> pick the workspace -> paste this JSON manifest:
{
  "display_information": { "name": "Diri" },
  "features": { "bot_user": { "display_name": "Diri", "always_online": true } },
  "oauth_config": {
    "scopes": {
      "bot": ["app_mentions:read", "chat:write", "im:history", "im:read", "channels:history", "groups:history"]
    }
  },
  "settings": {
    "event_subscriptions": { "bot_events": ["app_mention", "message.im"] },
    "interactivity": { "is_enabled": false },
    "org_deploy_enabled": false,
    "socket_mode_enabled": true
  }
}
3. Click Create -> "Install to Workspace" -> Allow -> copy the Bot User OAuth Token (xoxb-...).
4. Open "Basic Information" -> "App-Level Tokens" -> "Generate Token and Scopes" -> add scope "connections:write" -> copy the App Token (xapp-...).
5. Call diri_connect_source(kind="slack", app_token="xapp-...", bot_token="xoxb-...").
6. Call diri_create_route(source="slack", event="app_mention", ...). Socket Mode connects automatically once a route uses it. Invite @Diri to channels you want it to hear.

## Slack — Option B: Events API HTTP webhook (requires a public HTTPS tunnel)
1. Call diri_connect_source(kind="slack", name="slack") to reserve the source and get webhook_url (http://127.0.0.1:7463/hook/slack).
2. Expose port 7463 publicly over HTTPS (see Tunneling below).
3. In https://api.slack.com/apps?new_app=1, create an app (same scopes as above, socket_mode_enabled: false), install it, and copy its Signing Secret (Basic Information) + Bot Token (xoxb-..., for replies).
4. Save the Signing Secret in Diri BEFORE setting Slack's Request URL:
   diri_connect_source(source="slack", secret="<signing_secret>", bot_token="xoxb-...")
   Diri starts listening immediately and automatically answers Slack's url_verification challenge.
5. In Slack -> Event Subscriptions -> Enable Events -> set Request URL to https://<tunnel-host>/hook/slack -> subscribe to app_mention / message.im -> Save.
6. Call diri_create_route(source="slack", event="app_mention", ...).

## GitHub webhook
1. Call diri_connect_source(kind="github") -> returns webhook_url and generated_secret (returned once).
2. Expose port 7463 via a tunnel so GitHub can reach https://<tunnel-host>/hook/<name>.
3. Create the repo/org webhook via gh CLI or Computer Use (https://github.com/<owner>/<repo>/settings/hooks/new):
   - Payload URL: https://<tunnel-host>/hook/<name>
   - Content type: application/json
   - Secret: <generated_secret>
   - Events: pull_request, issue_comment, issues, push, etc.
4. Optional: pass api_token (GitHub PAT) so diri_events_reply can post PR/issue comments (still gated for owner approval).
5. Call diri_create_route(source="github", event="pull_request.opened", ...).

## Linear / Sentry / Vercel webhooks (provider generates signing secret)
1. Call diri_connect_source(kind="linear"|"sentry"|"vercel") -> returns webhook_url and starts listening.
2. Expose port 7463 via a tunnel and create the webhook in the provider pointing to https://<tunnel-host>/hook/<name>.
3. Copy the provider's signing secret (Sentry: Client Secret) and save it:
   diri_connect_source(source="<name>", secret="<signing_secret>")
4. Call diri_create_route(source="<name>", event="issue.*", ...).

## Generic webhook
- Call diri_connect_source(kind="webhook", name="my-hook") -> returns webhook_url and generated_secret.
- Callers authenticate with Authorization: Bearer <secret>, X-Hub-Signature-256: sha256=<hmac>, or X-Signature: <hmac>.
- Pass open=true only for trusted local-only unsigned webhooks.

## Tunneling local port 7463
Diri listens on 127.0.0.1:7463 (or the webhook_port from diri_list_event_sources). Expose it with:
- Tailscale Funnel (persistent HTTPS URL): tailscale funnel --bg 7463
- Cloudflare Quick Tunnel (temporary HTTPS URL): cloudflared tunnel --url http://127.0.0.1:7463

## Security notes
- Any credential field also accepts "${ENV_VAR}" references (expanded at runtime, never saved expanded).
- Outbound replies sent via diri_events_reply from external-event sessions wait for the user's approval in Diri.`

events_setup_guide_text :: proc() -> string {
	return EVENTS_SETUP_GUIDE
}

// Keys that would carry a secret. Refused unread on route tools; source tools allow only the
// explicit credential fields in EVR_SOURCE_CRED_KEYS.
@(private = "file")
EVR_SECRET_KEYS :: [?]string{"token", "secret", "app_token", "bot_token", "api_token", "signing_secret", "client_secret", "password", "api_key", "key"}

@(private = "file")
evr_is_source_cred_key :: proc(k: string) -> bool {
	return k == "secret" || k == "app_token" || k == "bot_token" || k == "api_token"
}

@(private = "file")
evr_key_looks_secret :: proc(k: string) -> bool {
	if k == "rotate_secret" do return false
	for s in EVR_SECRET_KEYS do if k == s do return true
	low := strings.to_lower(k, context.temp_allocator)
	return strings.contains(low, "token") || strings.contains(low, "secret") || strings.contains(low, "password") || low == "key" || low == "api_key"
}

@(private = "file")
evr_has_secret_key :: proc(o: json.Object) -> bool {
	for k, _ in o do if evr_key_looks_secret(k) do return true
	return false
}

@(private = "file")
evr_has_disallowed_secret_key :: proc(o: json.Object) -> (string, bool) {
	for k, _ in o {
		if evr_key_looks_secret(k) && !evr_is_source_cred_key(k) do return k, true
	}
	return "", false
}

@(private = "file")
evr_err :: proc(code, message: string, field := "") -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":{"code":`)
	json_write_str(&sb, code)
	strings.write_string(&sb, `,"message":`)
	json_write_str(&sb, message)
	if len(field) > 0 {
		strings.write_string(&sb, `,"field":`)
		json_write_str(&sb, field)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
evr_check_not_tainted :: proc(d: ^Daemon, o: json.Object) -> string {
	cid := strings.trim_space(json_obj_str(o, "caller_session_id", ""))
	if len(cid) == 0 do return ""
	if ti := store_find_thread(&d.state, cid); ti >= 0 && d.state.threads[ti].tainted {
		return evr_err("tainted_session", "Sessions started by an untrusted external event can't add, change, delete, or test event sources.")
	}
	return ""
}

@(private = "file")
evr_default_model :: proc(d: ^Daemon) -> string {
	return len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id()
}

@(private = "file")
evr_webhook_port :: proc(d: ^Daemon) -> int {
	if d.events.webhook_bound_port > 0 do return d.events.webhook_bound_port
	if d.events.config.webhook_port > 0 do return d.events.config.webhook_port
	return EVENTS_DEFAULT_WEBHOOK_PORT
}

@(private = "file")
evr_webhook_base_url :: proc(d: ^Daemon) -> string {
	return fmt.tprintf("http://127.0.0.1:%d/hook/", evr_webhook_port(d))
}

@(private = "file")
evr_webhook_url_for :: proc(d: ^Daemon, name: string) -> string {
	return fmt.tprintf("http://127.0.0.1:%d/hook/%s", evr_webhook_port(d), name)
}

@(private = "file")
evr_slack_mode :: proc(s: ^Event_Source) -> string {
	if len(events_expand_env(s.app_token, context.temp_allocator)) > 0 do return "socket_mode"
	if len(events_expand_env(s.secret, context.temp_allocator)) > 0 do return "webhook"
	return "unconfigured"
}

@(private = "file")
evr_valid_source_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 do return false
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c <= 0x20 || c == '/' || c == '\\' || c == '"' || c == '?' || c == '#' || c == '&' || c == '%' {
			return false
		}
	}
	return true
}

@(private = "file")
evr_unique_source_name :: proc(cfg: ^Event_Config, base: string) -> string {
	for i in 1 ..< 100 {
		cand := i == 1 ? base : fmt.tprintf("%s-%d", base, i)
		if events_find_source_by_name(cfg, cand) < 0 do return cand
	}
	return fmt.tprintf("%s-%d", base, diri_now_unix())
}

@(private = "file")
evr_validate_cred :: proc(o: json.Object, key: string) -> (val: string, present: bool, err: string) {
	v, has := o[key]
	if !has do return "", false, ""
	s, is_s := v.(json.String)
	if !is_s do return "", true, evr_err("invalid_argument", fmt.tprintf("%s must be a string.", key), key)
	t := strings.trim_space(s)
	if len(t) > 4096 || strings.contains_any(t, "\r\n") {
		return "", true, evr_err("invalid_argument", fmt.tprintf("%s must be a single line under 4096 bytes.", key), key)
	}
	if len(t) > 0 && !strings.has_prefix(t, "${") {
		if key == "app_token" && !strings.has_prefix(t, "xapp-") {
			return "", true, evr_err("invalid_argument", "App tokens start with xapp- (or use ${ENV_VAR}).", "app_token")
		}
		if key == "bot_token" && !strings.has_prefix(t, "xoxb-") {
			return "", true, evr_err("invalid_argument", "Bot tokens start with xoxb- (or use ${ENV_VAR}).", "bot_token")
		}
	}
	return t, true, ""
}

@(private = "file")
evr_set_command_argv :: proc(argv: ^[dynamic]string, cmd: string) {
	for a in argv^ do delete(a)
	clear(argv)
	when ODIN_OS == .Windows {
		append(argv, strings.clone("cmd.exe"), strings.clone("/c"), strings.clone(cmd))
	} else {
		append(argv, strings.clone("/bin/sh"), strings.clone("-c"), strings.clone(cmd))
	}
}

// Live status text per source, as the GUI gets it.
@(private = "file")
evr_refresh_status :: proc(d: ^Daemon) {
	sb := strings.builder_make(context.temp_allocator)
	events_build_state_payload_json(&d.events, &sb)
}

// "Today 14:05", "Yesterday 9:00", "Dec 3 18:20".
events_time_words :: proc(t, now: i64) -> string {
	if t <= 0 do return ""
	l := sched_local(SCHED_LOCAL_ZONE, t)
	n := sched_local(SCHED_LOCAL_ZONE, now)
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	if l.day == n.day do return fmt.tprintf("Today %d:%02d", l.hour, l.minute)
	if l.day == n.day - 1 do return fmt.tprintf("Yesterday %d:%02d", l.hour, l.minute)
	return fmt.tprintf("%s %d %d:%02d", MONTHS[clamp(l.month - 1, 0, 11)], l.mday, l.hour, l.minute)
}

// What happened to an event, for agents ("started", …) and people ("Started an agent", …).
events_outcome_words :: proc(outcome: string) -> (code, words: string) {
	switch outcome {
	case "dispatched":                  return "started", "Started an agent"
	case "debounced":                   return "merged", "Waiting to merge with the next event"
	case "throttled":                   return "slowed", "Skipped: too soon after the last one"
	case "filtered_when":               return "filtered", "Skipped by the filter"
	case "bad_signature":               return "rejected", "Rejected: the signature didn't match"
	case "rate_limited":                return "rate_limited", "Rejected: too many events"
	case "duplicate":                   return "duplicate", "Skipped: duplicate message"
	case "stale":                       return "stale", "Skipped: message too old"
	case "blocked_not_self_chat":       return "blocked", "Skipped: not your self-chat"
	case "ignored_outgoing_other_chat": return "ignored", "Skipped: outgoing message in another chat"
	case "blocked_chat":                return "blocked", "Skipped: chat not in allowlist"
	case "blocked_sender":              return "blocked", "Skipped: sender not in allowlist"
	case "no_wake_word":                return "filtered", "Skipped: missing wake word"
	case "paused":                      return "paused", "Skipped: paused via chat command"
	case "max_bot_hops":                return "paused", "Paused: agent-to-agent turn limit reached"
	case "command":                     return "command", "Handled chat control command"
	case "failed":                      return "failed", "Failed"
	}
	return "no_route", "No route took it"
}

// The log entries a route took, newest first (route_id, or the name for entries written before
// entries carried the id).
events_log_is_route :: proc(e: ^Event_Log_Entry, r: ^Event_Route) -> bool {
	if len(e.route_id) > 0 do return e.route_id == r.id
	return len(e.route_name) > 0 && e.route_name == r.name
}

// A route in plain fields. No secrets live on routes; sources are never written here.
@(private = "file")
evr_write_route :: proc(sb: ^strings.Builder, d: ^Daemon, r: ^Event_Route) {
	cfg := &d.events.config
	strings.write_string(sb, `{"route_id":`)
	json_write_str(sb, r.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, r.name)
	fmt.sbprintf(sb, `,"on":%v,"summary":`, r.enabled)
	json_write_str(sb, events_route_sentence(r, cfg.sources[:], d.state.groups[:], evr_default_model(d)))
	strings.write_string(sb, `,"source":`)
	json_write_str(sb, r.source_name)
	src, _, _ := events_route_source(cfg.sources[:], r.source_name)
	if src == nil && r.source_name != "*" do strings.write_string(sb, `,"source_connected":false`)
	strings.write_string(sb, `,"event":`)
	json_write_str(sb, len(r.event_glob) > 0 ? r.event_glob : "*")
	strings.write_string(sb, `,"filter":[`)
	for &c, i in r.when_conds {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"field":`)
		json_write_str(sb, events_filter_field(c.path))
		strings.write_string(sb, `,"op":`)
		json_write_str(sb, event_when_op_str(c.op))
		if c.op != .Exists {
			strings.write_string(sb, `,"value":`)
			json_write_str(sb, c.value)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `],"project":`)
	json_write_str(sb, events_project_words(d.state.groups[:], r.group_idx, r.cwd))
	cwd := r.cwd
	if len(cwd) == 0 && r.group_idx >= 0 && r.group_idx < len(d.state.groups) do cwd = d.state.groups[r.group_idx].path
	strings.write_string(sb, `,"cwd":`)
	json_write_str(sb, cwd)
	strings.write_string(sb, `,"agent":`)
	json_write_str(sb, model_spec_by_id(len(r.model_id) > 0 ? r.model_id : evr_default_model(d)).id)
	strings.write_string(sb, `,"prompt":`)
	json_write_str(sb, r.prompt_tpl)
	strings.write_string(sb, `,"sessions":`)
	json_write_str(sb, r.routing_mode == .Shared_Thread ? "one_session" : "per_conversation")
	strings.write_string(sb, `,"replies":`)
	json_write_str(sb, r.auto_reply_origin ? "auto_reply_origin" : (r.approval_policy == .Auto_Send ? "posted_without_asking" : "wait_for_ok"))
	if len(r.wake_word) > 0 {
		strings.write_string(sb, `,"wake_word":`)
		json_write_str(sb, r.wake_word)
	}
	if len(r.allowed_chats) > 0 {
		strings.write_string(sb, `,"allowed_chats":[`)
		for c, ci in r.allowed_chats {
			if ci > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, c)
		}
		strings.write_byte(sb, ']')
	}
	if len(r.allowed_senders) > 0 {
		strings.write_string(sb, `,"allowed_senders":[`)
		for s, si in r.allowed_senders {
			if si > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, s)
		}
		strings.write_byte(sb, ']')
	}
	if r.self_chat_only do strings.write_string(sb, `,"self_chat_only":true`)
	if r.owner_self_trust do strings.write_string(sb, `,"owner_self_trust":true`)
	if r.auto_reply_origin do strings.write_string(sb, `,"auto_reply":true`)
	if len(r.reply_prefix) > 0 {
		strings.write_string(sb, `,"reply_prefix":`)
		json_write_str(sb, r.reply_prefix)
	}
	if r.max_bot_hops > 0 do fmt.sbprintf(sb, `,"max_bot_hops":%d`, r.max_bot_hops)
	if r.max_per_min > 0 do fmt.sbprintf(sb, `,"max_per_min":%d`, r.max_per_min)
	if r.debounce_ms > 0 do fmt.sbprintf(sb, `,"debounce_ms":%d`, r.debounce_ms)
	if r.paused_by_chat do strings.write_string(sb, `,"paused":true`)
	strings.write_byte(sb, '}')
}

@(private = "file")
evr_op_sources :: proc(d: ^Daemon) -> string {
	evr_refresh_status(d)
	cfg := &d.events.config
	port := evr_webhook_port(d)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":true,"webhook_port":%d,"webhook_running":%v,"webhook_base_url":`, port, d.events.webhook_running)
	json_write_str(&sb, evr_webhook_base_url(d))
	strings.write_string(&sb, `,"sources":[`)
	for &s, i in cfg.sources {
		if i > 0 do strings.write_byte(&sb, ',')
		words, code, _ := events_source_status(cfg.routes[:], &s, .EN)
		strings.write_string(&sb, `{"source":`)
		json_write_str(&sb, s.name)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, event_source_kind_str(s.kind))
		fmt.sbprintf(&sb, `,"on":%v,"status":`, s.enabled)
		json_write_str(&sb, code)
		strings.write_string(&sb, `,"status_words":`)
		json_write_str(&sb, words)
		n := 0
		for &r in cfg.routes do if r.source_name == s.name do n += 1
		fmt.sbprintf(&sb, `,"routes":%d`, n)
		if s.kind == .Slack {
			mode := evr_slack_mode(&s)
			strings.write_string(&sb, `,"mode":`)
			json_write_str(&sb, mode)
			if mode != "socket_mode" {
				strings.write_string(&sb, `,"webhook_url":`)
				json_write_str(&sb, evr_webhook_url_for(d, s.name))
			}
		} else if event_source_is_webhook_kind(s.kind) {
			strings.write_string(&sb, `,"webhook_url":`)
			json_write_str(&sb, evr_webhook_url_for(d, s.name))
			if s.kind == .Webhook && s.open do strings.write_string(&sb, `,"open":true`)
		}
		if len(s.path) > 0 && event_source_is_local_kind(s.kind) {
			strings.write_string(&sb, `,"path":`)
			json_write_str(&sb, s.path)
		}
		if s.kind == .Folder && len(s.glob) > 0 {
			strings.write_string(&sb, `,"pattern":`)
			json_write_str(&sb, s.glob)
		}
		if s.kind == .Command && s.interval_secs > 0 {
			fmt.sbprintf(&sb, `,"interval_secs":%d`, s.interval_secs)
		}
		if len(s.last_error) > 0 {
			strings.write_string(&sb, `,"last_error":`)
			json_write_str(&sb, s.last_error)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"connect_with_tool":["slack","whatsapp","imessage","telegram","obsidian","github","linear","sentry","vercel","webhook","folder","git","command"],"setup_guide":"diri://events-setup"}`)
	return strings.to_string(sb)
}

@(private = "file")
evr_op_routes :: proc(d: ^Daemon) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"routes":[`)
	for &r, i in d.events.config.routes {
		if i > 0 do strings.write_byte(&sb, ',')
		evr_write_route(&sb, d, &r)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
evr_kind_list :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	for k, i in Event_Source_Kind {
		if int(k) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, event_source_kind_str(k))
		_ = i
	}
	return strings.to_string(sb)
}

// A source name from an agent: the exact name, "*", or a kind with exactly one source of it.
@(private = "file")
evr_resolve_source :: proc(d: ^Daemon, raw: string, allow_wildcard := true) -> (name: string, err: string) {
	q := strings.trim_space(raw)
	if len(q) == 0 do return "", evr_err("missing_argument", "Pass source: a name from diri_list_event_sources, or its kind.", "source")
	if allow_wildcard && q == "*" do return q, ""
	cfg := &d.events.config
	for &s in cfg.sources do if s.name == q do return s.name, ""
	for &s in cfg.sources do if strings.equal_fold(s.name, q) do return s.name, ""
	if k, is_kind := event_source_kind_from_str(q); is_kind {
		found := -1
		count := 0
		for &s, i in cfg.sources do if s.kind == k {found = i; count += 1}
		if count == 1 do return cfg.sources[found].name, ""
		label := event_source_kind_label(k)
		if count == 0 {
			return "", evr_err("source_not_connected", fmt.tprintf("No %s source yet. Connect it with diri_connect_source first (read diri://events-setup for provider steps).", label), "source")
		}
		return "", evr_err("ambiguous_source", fmt.tprintf("More than one %s source is connected; pass its name from diri_list_event_sources.", label), "source")
	}
	names := strings.builder_make(context.temp_allocator)
	for &s, i in cfg.sources {
		if i > 0 do strings.write_string(&names, ", ")
		strings.write_string(&names, s.name)
	}
	known := strings.to_string(names)
	if len(known) == 0 do known = "none"
	return "", evr_err("source_not_found", fmt.tprintf("No source named “%s”. Connected: %s. Kinds: %s.", q, known, evr_kind_list()), "source")
}

@(private = "file")
evr_valid_event :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 do return false
	for c in s {
		if c == ' ' || c == '\t' || c == '\n' || c == '"' || c < 0x20 do return false
	}
	return true
}

@(private = "file")
EVR_NORMALIZED_FIELDS :: [?]string{"text", "sender", "channel", "title", "url", "repo", "action", "level", "event_type", "source", "thread_key", "identifier"}

// The filter from its tool shape into `when` conditions.
@(private = "file")
evr_parse_filter :: proc(v: json.Value, out: ^[dynamic]Event_When_Cond) -> string {
	if _, is_null := v.(json.Null); is_null do return ""
	arr, is_a := v.(json.Array)
	if !is_a do return evr_err("invalid_filter", "filter is a list of {field, op, value}.", "filter")
	if len(arr) > 16 do return evr_err("invalid_filter", "At most 16 filter conditions.", "filter")
	for item, i in arr {
		o, is_o := item.(json.Object)
		if !is_o do return evr_err("invalid_filter", fmt.tprintf("filter[%d] is not an object {field, op, value}.", i), "filter")
		field := strings.trim_space(json_obj_str(o, "field", json_obj_str(o, "path", "")))
		if len(field) == 0 || strings.contains_any(field, " \t\"") do return evr_err("invalid_filter", fmt.tprintf("filter[%d] needs a field, e.g. text or user.id.", i), "filter")
		op_s := strings.to_lower(strings.trim_space(json_obj_str(o, "op", "")), context.temp_allocator)
		op: Event_When_Op
		switch op_s {
		case "eq", "is", "equals":       op = .Eq
		case "neq", "is_not", "not":     op = .Neq
		case "contains":                 op = .Contains
		case "prefix", "starts_with":    op = .Prefix
		case "exists", "set":            op = .Exists
		case: return evr_err("invalid_filter", fmt.tprintf("filter[%d].op must be eq, neq, contains, prefix or exists.", i), "filter")
		}
		value := json_obj_str(o, "value", "")
		if op != .Exists && !("value" in o) do return evr_err("invalid_filter", fmt.tprintf("filter[%d] needs a value.", i), "filter")
		path := field
		normalized := false
		for f in EVR_NORMALIZED_FIELDS do if f == field {normalized = true; break}
		if !normalized && !strings.has_prefix(field, "payload.") && !strings.has_prefix(field, "state.") do path = fmt.tprintf("payload.%s", field)
		append(out, Event_When_Cond{path = strings.clone(path), op = op, value = strings.clone(value)})
	}
	return ""
}

// A project from an agent: a sidebar project name, its path, or a folder path.
@(private = "file")
evr_resolve_project :: proc(d: ^Daemon, raw: string) -> (group: int, cwd: string, err: string) {
	q := strings.trim_space(raw)
	for &g, gi in d.state.groups do if strings.equal_fold(g.name, q) || g.path == q do return gi, "", ""
	expanded := q
	if strings.has_prefix(q, "~/") do expanded = fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), q[2:])
	if path_abs(expanded) && os.is_dir(expanded) {
		clean := strings.trim_right(path_clean(expanded), "/")
		for &g, gi in d.state.groups do if project_holds(g.path, clean, "") do return gi, clean, ""
		return -1, clean, ""
	}
	// "anaralabs/anara": a project whose path ends that way.
	for &g, gi in d.state.groups do if strings.has_suffix(g.path, fmt.tprintf("/%s", strings.trim(q, "/"))) do return gi, "", ""
	names := strings.builder_make(context.temp_allocator)
	for &g, i in d.state.groups {
		if i > 0 do strings.write_string(&names, ", ")
		strings.write_string(&names, len(g.name) > 0 ? g.name : g.path)
	}
	known := strings.to_string(names)
	if len(known) == 0 do known = "none"
	return -1, "", evr_err("project_not_found", fmt.tprintf("No project “%s”. Projects: %s. A full folder path also works.", q, known), "project")
}

@(private = "file")
evr_str_arg :: proc(o: json.Object, key: string) -> (string, bool) {
	v, has := o[key]
	if !has do return "", false
	s, is_s := v.(json.String)
	if !is_s do return "", true
	return s, true
}

@(private = "file")
evr_op_upsert :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	if evr_has_secret_key(o) do return evr_err("tokens_not_accepted", "Routes don't take tokens or secrets; pass credentials to diri_connect_source instead.")
	cfg := &d.events.config
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	creating := len(rid) == 0
	idx := -1
	if !creating {
		idx = events_find_route_by_id(cfg, rid)
		if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
	}
	for k, v in o {
		switch k {
		case "source", "event", "project", "agent", "prompt", "sessions", "name", "route_id", "caller_session_id", "wake_word", "reply_prefix":
			if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", fmt.tprintf("%s must be a string.", k), k)
		case "on", "self_chat_only", "owner_self_trust", "auto_reply":
			if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", fmt.tprintf("%s must be true or false.", k), k)
		case "allowed_chats", "allowed_senders":
			if _, is_a := v.(json.Array); !is_a do return evr_err("invalid_argument", fmt.tprintf("%s must be an array of strings.", k), k)
		}
	}

	caller: ^Store_Thread
	if cid := json_obj_str(o, "caller_session_id", ""); len(cid) > 0 {
		if ti := store_find_thread(&d.state, cid); ti >= 0 do caller = &d.state.threads[ti]
	}

	r: Event_Route
	if creating {
		r = Event_Route{enabled = true, routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1}
		if caller != nil {
			r.group_idx = caller.group_idx
			r.cwd = strings.clone(caller.cwd)
			r.model_id = strings.clone(caller.model_id)
		} else {
			r.model_id = strings.clone(evr_default_model(d))
		}
	} else {
		r = event_route_clone(&cfg.routes[idx])
	}
	ok := false
	defer if !ok do event_route_destroy(&r)
	set :: proc(dst: ^string, v: string) {
		delete(dst^)
		dst^ = strings.clone(v)
	}

	if s, has := evr_str_arg(o, "source"); has || creating {
		name, err := evr_resolve_source(d, s)
		if len(err) > 0 do return err
		set(&r.source_name, name)
	}
	if s, has := evr_str_arg(o, "event"); has || creating {
		ev := strings.trim_space(s)
		if len(ev) == 0 do return evr_err("missing_argument", "Pass event: e.g. app_mention, pull_request.opened, or *.", "event")
		if !evr_valid_event(ev) do return evr_err("invalid_event", "event is one event type without spaces, e.g. app_mention or pull_request.*.", "event")
		set(&r.event_glob, ev)
	}
	if fv, has := o["filter"]; has {
		conds: [dynamic]Event_When_Cond
		if err := evr_parse_filter(fv, &conds); len(err) > 0 {
			for &c in conds do event_when_cond_destroy(&c)
			delete(conds)
			return err
		}
		for &c in r.when_conds do event_when_cond_destroy(&c)
		delete(r.when_conds)
		r.when_conds = conds
	}
	if s, has := evr_str_arg(o, "project"); has && len(strings.trim_space(s)) > 0 {
		g, cwd, err := evr_resolve_project(d, s)
		if len(err) > 0 do return err
		r.group_idx = g
		set(&r.cwd, cwd)
	}
	if s, has := evr_str_arg(o, "agent"); has && len(strings.trim_space(s)) > 0 {
		spec, matched := mention_resolve_model(s)
		if !matched do return evr_err("unknown_agent", fmt.tprintf("No agent or model “%s”. Try claude, codex, gemini, or a model ID.", strings.trim_space(s)), "agent")
		set(&r.model_id, spec.id)
	}
	if s, has := evr_str_arg(o, "prompt"); has {
		if len(s) > 8000 do return evr_err("invalid_argument", "prompt is at most 8000 characters.", "prompt")
		set(&r.prompt_tpl, strings.trim_space(s))
	}
	if s, has := evr_str_arg(o, "sessions"); has {
		switch strings.trim_space(s) {
		case "per_conversation", "": r.routing_mode = .Thread_Keyed
		case "one_session":         r.routing_mode = .Shared_Thread
		case: return evr_err("invalid_argument", "sessions is per_conversation or one_session.", "sessions")
		}
	}
	if "on" in o do r.enabled = json_obj_bool(o, "on", true)
	if s, has := evr_str_arg(o, "wake_word"); has {
		w := strings.trim_space(s)
		if len(w) > 64 do return evr_err("invalid_argument", "wake_word is at most 64 characters.", "wake_word")
		set(&r.wake_word, w)
	}
	if s, has := evr_str_arg(o, "reply_prefix"); has {
		p := strings.trim_space(s)
		if len(p) > 48 do return evr_err("invalid_argument", "reply_prefix is at most 48 characters.", "reply_prefix")
		set(&r.reply_prefix, p)
	}
	if "self_chat_only" in o do r.self_chat_only = json_obj_bool(o, "self_chat_only", false)
	if "owner_self_trust" in o do r.owner_self_trust = json_obj_bool(o, "owner_self_trust", false)
	if "auto_reply" in o do r.auto_reply_origin = json_obj_bool(o, "auto_reply", false)
	if "max_bot_hops" in o do r.max_bot_hops = clamp(json_obj_int(o, "max_bot_hops", 0), 0, 20)
	if "max_per_min" in o do r.max_per_min = clamp(json_obj_int(o, "max_per_min", 0), 0, 60)
	if "debounce_ms" in o do r.debounce_ms = clamp(json_obj_int(o, "debounce_ms", 0), 0, 30000)
	if ac, has := o["allowed_chats"].(json.Array); has {
		for c in r.allowed_chats do delete(c)
		clear(&r.allowed_chats)
		for item in ac {
			s, is_s := item.(json.String)
			if !is_s do return evr_err("invalid_argument", "allowed_chats items must be strings.", "allowed_chats")
			if t := strings.trim_space(s); len(t) > 0 do append(&r.allowed_chats, strings.clone(t))
		}
	}
	if as, has := o["allowed_senders"].(json.Array); has {
		for s in r.allowed_senders do delete(s)
		clear(&r.allowed_senders)
		for item in as {
			s, is_s := item.(json.String)
			if !is_s do return evr_err("invalid_argument", "allowed_senders items must be strings.", "allowed_senders")
			if t := strings.trim_space(s); len(t) > 0 do append(&r.allowed_senders, strings.clone(t))
		}
	}
	// Default a short coalescing debounce on newly created guarded messaging routes so
	// multi-message human typing bursts merge into one agent turn automatically.
	if creating && !("debounce_ms" in o) && event_route_has_chat_guards(&r) {
		if src, _, _ := events_route_source(cfg.sources[:], r.source_name); src != nil && event_provider_is_messaging(src.kind) {
			r.debounce_ms = 1500
		}
	}
	if s, has := evr_str_arg(o, "name"); has && len(strings.trim_space(s)) > 0 {
		n := strings.trim_space(s)
		if len(n) > 80 do return evr_err("invalid_argument", "name is at most 80 characters.", "name")
		set(&r.name, n)
	} else if creating {
		t := events_cap_first(events_trigger_words(cfg.sources[:], r.source_name, r.event_glob))
		if len(t) > 60 {
			k := 60
			for k > 0 && (t[k] & 0xC0) == 0x80 do k -= 1
			t = fmt.tprintf("%s…", t[:k])
		}
		set(&r.name, t)
	}

	if creating {
		d.events.next_seq += 1
		r.id = fmt.aprintf("rt-%d-%d", diri_now_unix(), d.events.next_seq)
		append(&cfg.routes, r)
		idx = len(cfg.routes) - 1
	} else {
		event_route_destroy(&cfg.routes[idx])
		cfg.routes[idx] = r
	}
	ok = true
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"route":`)
	evr_write_route(&sb, d, &cfg.routes[idx])
	// Say when the route can't fire yet, so the agent knows what's left to finish.
	if src, _, _ := events_route_source(cfg.sources[:], cfg.routes[idx].source_name); src != nil {
		evr_refresh_status(d)
		words, code, _ := events_source_status(cfg.routes[:], src, .EN)
		if code == "needs_setup" || code == "error" || code == "paused" {
			strings.write_string(&sb, `,"note":`)
			json_write_str(&sb, fmt.tprintf("The %s source can't receive events yet: %s. Finish setup with diri_connect_source(source=%q, ...) or in Settings › Events.", src.name, words, src.name))
		}
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

event_route_clone :: proc(r: ^Event_Route) -> Event_Route {
	c := r^
	c.id = strings.clone(r.id)
	c.name = strings.clone(r.name)
	c.source_name = strings.clone(r.source_name)
	c.event_glob = strings.clone(r.event_glob)
	c.dedupe_key_tpl = strings.clone(r.dedupe_key_tpl)
	c.shared_thread_id = strings.clone(r.shared_thread_id)
	c.cwd = strings.clone(r.cwd)
	c.model_id = strings.clone(r.model_id)
	c.prompt_tpl = strings.clone(r.prompt_tpl)
	c.when_conds = make([dynamic]Event_When_Cond, 0, len(r.when_conds))
	for &w in r.when_conds do append(&c.when_conds, Event_When_Cond{path = strings.clone(w.path), op = w.op, value = strings.clone(w.value)})
	c.wake_word = strings.clone(r.wake_word)
	c.reply_prefix = strings.clone(r.reply_prefix)
	c.allowed_chats = make([dynamic]string, 0, len(r.allowed_chats))
	for ch in r.allowed_chats do append(&c.allowed_chats, strings.clone(ch))
	c.allowed_senders = make([dynamic]string, 0, len(r.allowed_senders))
	for sd in r.allowed_senders do append(&c.allowed_senders, strings.clone(sd))
	return c
}

@(private = "file")
evr_op_delete :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	if len(rid) == 0 do return evr_err("missing_argument", "Pass route_id from diri_list_routes.", "route_id")
	idx := events_find_route_by_id(&d.events.config, rid)
	if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
	event_route_destroy(&d.events.config.routes[idx])
	ordered_remove(&d.events.config.routes, idx)
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)
	return `{"ev":"mcp_result","ok":true}`
}

@(private = "file")
evr_op_runs :: proc(d: ^Daemon, o: json.Object) -> string {
	cfg := &d.events.config
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	limit := clamp(json_obj_int(o, "limit", 10), 1, 50)
	only: ^Event_Route
	if len(rid) > 0 {
		idx := events_find_route_by_id(cfg, rid)
		if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
		only = &cfg.routes[idx]
	}
	now := diri_now_unix()
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"runs":[`)
	n := 0
	log := d.events.log_entries[:]
	for i := len(log) - 1; i >= 0 && n < limit; i -= 1 {
		e := &log[i]
		owner: ^Event_Route
		if only != nil {
			if !events_log_is_route(e, only) do continue
			owner = only
		} else {
			for &r in cfg.routes do if events_log_is_route(e, &r) {owner = &r; break}
			if owner == nil do continue
		}
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		code, words := events_outcome_words(e.outcome)
		strings.write_string(&sb, `{"route_id":`)
		json_write_str(&sb, owner.id)
		fmt.sbprintf(&sb, `,"at_ms":%d,"when":`, e.timestamp_ms)
		json_write_str(&sb, events_time_words(e.timestamp_ms / 1000, now))
		strings.write_string(&sb, `,"event":`)
		json_write_str(&sb, e.event_type)
		strings.write_string(&sb, `,"what":`)
		json_write_str(&sb, e.summary)
		strings.write_string(&sb, `,"outcome":`)
		json_write_str(&sb, code)
		strings.write_string(&sb, `,"outcome_words":`)
		json_write_str(&sb, words)
		if len(e.thread_id) > 0 {
			strings.write_string(&sb, `,"session_id":`)
			json_write_str(&sb, e.thread_id)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// Builds the standard non-echoing response after connecting or updating a source.
// `generated_secret` is non-empty ONLY when Diri just freshly generated it via CSPRNG.
@(private = "file")
evr_write_source_reply :: proc(d: ^Daemon, s: ^Event_Source, generated_secret := "") -> string {
	evr_refresh_status(d)
	cfg := &d.events.config
	words, code, _ := events_source_status(cfg.routes[:], s, .EN)
	port := evr_webhook_port(d)
	url := evr_webhook_url_for(d, s.name)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"source":`)
	json_write_str(&sb, s.name)
	strings.write_string(&sb, `,"kind":`)
	json_write_str(&sb, event_source_kind_str(s.kind))
	fmt.sbprintf(&sb, `,"on":%v,"status":`, s.enabled)
	json_write_str(&sb, code)
	strings.write_string(&sb, `,"status_words":`)
	json_write_str(&sb, words)

	show_url := event_source_is_webhook_kind(s.kind)
	if s.kind == .Slack {
		mode := evr_slack_mode(s)
		strings.write_string(&sb, `,"mode":`)
		json_write_str(&sb, mode)
		if mode != "socket_mode" do show_url = true
	}
	if show_url {
		strings.write_string(&sb, `,"webhook_url":`)
		json_write_str(&sb, url)
		fmt.sbprintf(&sb, `,"webhook_port":%d`, port)
	}
	if len(generated_secret) > 0 {
		strings.write_string(&sb, `,"generated_secret":`)
		json_write_str(&sb, generated_secret)
	}
	if s.kind == .Webhook && s.open {
		strings.write_string(&sb, `,"open":true`)
	}
	if help := events_kind_help_url(s.kind); len(help) > 0 {
		strings.write_string(&sb, `,"help_url":`)
		json_write_str(&sb, s.kind == .Slack ? "https://api.slack.com/apps?new_app=1" : help)
	}
	if !event_source_is_local_kind(s.kind) {
		strings.write_string(&sb, `,"setup_guide":"diri://events-setup"`)
	}

	// Tailored next-step guidance for the agent.
	next := ""
	has_route := events_source_has_enabled_route(cfg, s.name)
	switch s.kind {
	case .Slack:
		mode := evr_slack_mode(s)
		if code == "needs_setup" {
			if len(events_expand_env(s.app_token, context.temp_allocator)) > 0 && len(events_expand_env(s.bot_token, context.temp_allocator)) == 0 {
				next = fmt.tprintf("Add bot_token (xoxb-...) with diri_connect_source(source=%q, bot_token=...) to finish Slack Socket Mode setup.", s.name)
			} else {
				next = fmt.tprintf("Read diri://events-setup for the Slack manifest. For Socket Mode (no tunnel), create the app at https://api.slack.com/apps?new_app=1 and call diri_connect_source(source=%q, app_token=..., bot_token=...). For Events API webhook, expose port %d via a tunnel and save the Signing Secret as secret before verifying %s.", s.name, port, url)
			}
		} else if mode == "webhook" && !has_route {
			next = fmt.tprintf("Diri is listening at %s (answers Slack url_verification automatically). Expose port %d via a tunnel (e.g. tailscale funnel %d or cloudflared), set Slack's Request URL, then create a route with diri_create_route.", url, port, port)
		} else if !has_route {
			next = "Create a route with diri_create_route; Slack Socket Mode connects once a route uses it."
		} else {
			next = "Source is ready. Verify with diri_test_event_source or check diri_list_event_sources."
		}
	case .GitHub, .Webhook:
		if code == "needs_setup" {
			next = fmt.tprintf("Save a signing secret with diri_connect_source(source=%q, secret=...) or rotate_secret=true.", s.name)
		} else if len(generated_secret) > 0 {
			next = fmt.tprintf("Save generated_secret now (it won't be shown again). Expose port %d via a tunnel, configure the provider webhook with %s (through your tunnel) and generated_secret, then create a route with diri_create_route.", port, url)
		} else if !has_route {
			next = fmt.tprintf("Diri is listening at %s. Expose port %d via a tunnel if receiving external events, then create a route with diri_create_route.", url, port)
		} else {
			next = "Source is ready. Verify with diri_test_event_source."
		}
	case .Linear, .Sentry, .Vercel:
		label := event_source_kind_label(s.kind)
		if code == "needs_setup" {
			next = fmt.tprintf("Expose port %d via a tunnel, create the webhook in %s pointing to %s (through your tunnel), then save %s's signing secret with diri_connect_source(source=%q, secret=...).", port, label, url, label, s.name)
		} else if !has_route {
			next = "Create a route with diri_create_route, then verify with diri_test_event_source."
		} else {
			next = "Source is ready. Verify with diri_test_event_source."
		}
	case .Folder, .Git, .Command:
		if !has_route {
			next = "Create a route with diri_create_route; the source starts watching once a route uses it."
		} else {
			next = "Source is active."
		}
	case .WhatsApp:
		if _, paired := whatsapp_find_paired_server_id(); !paired {
			next = "Pair WhatsApp under Settings > MCP servers (scan QR in WhatsApp > Linked Devices), then create a route with diri_create_route."
		} else if !has_route {
			next = "Create a route with diri_create_route (e.g. event=message.dm or message.group)."
		} else {
			next = "Source is active via the paired WhatsApp MCP server."
		}
	case .iMessage:
		if _, enabled := imessage_find_enabled_server_id(); !enabled {
			next = "Add iMessage under Settings > MCP servers and grant Full Disk Access to Diri, then create a route with diri_create_route."
		} else if !has_route {
			next = "Create a route with diri_create_route (e.g. event=message.dm or message.group)."
		} else {
			next = "Source is active via the local iMessage MCP server."
		}
	case .Telegram:
		if _, paired := telegram_find_paired_server_id(); !paired {
			next = "Pair Telegram under Settings > MCP servers (enter API credentials and scan QR in Telegram > Settings > Devices), then create a route with diri_create_route."
		} else if !has_route {
			next = "Create a route with diri_create_route (e.g. event=message.dm, message.group, or message.channel)."
		} else {
			next = "Source is active via the paired Telegram MCP server."
		}
	case .Obsidian:
		if _, ok := obsidian_find_configured_server_id(); !ok {
			next = "Choose an Obsidian vault folder in Settings > MCP servers, then create a route with diri_create_route."
		} else if !has_route {
			next = "Create a route with diri_create_route (e.g. event=note.created or note.modified)."
		} else {
			next = "Source is active via the connected Obsidian MCP server."
		}
	}
	strings.write_string(&sb, `,"next":`)
	json_write_str(&sb, next)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
evr_op_connect :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	if bad_k, bad := evr_has_disallowed_secret_key(o); bad {
		return evr_err("invalid_argument", fmt.tprintf("Unsupported credential field “%s”. Use secret, app_token, bot_token, or api_token.", bad_k), bad_k)
	}
	kind_s := strings.trim_space(json_obj_str(o, "kind", ""))
	kind, known := event_source_kind_from_str(kind_s)
	if !known do return evr_err("invalid_argument", fmt.tprintf("kind is one of: %s.", evr_kind_list()), "kind")

	// Validate credential fields without ever echoing their values.
	sec, _, sec_err := evr_validate_cred(o, "secret")
	if len(sec_err) > 0 do return sec_err
	app_t, _, app_err := evr_validate_cred(o, "app_token")
	if len(app_err) > 0 do return app_err
	bot_t, _, bot_err := evr_validate_cred(o, "bot_token")
	if len(bot_err) > 0 do return bot_err
	api_t, _, api_err := evr_validate_cred(o, "api_token")
	if len(api_err) > 0 do return api_err

	if v, has := o["on"]; has {
		if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "on must be true or false.", "on")
	}
	if v, has := o["open"]; has {
		if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "open must be true or false.", "open")
	}
	if v, has := o["name"]; has {
		if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", "name must be a string.", "name")
	}
	if v, has := o["api_url"]; has {
		if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", "api_url must be a string.", "api_url")
	}

	cfg := &d.events.config
	enabled := json_obj_bool(o, "on", true)
	open_unsigned := kind == .Webhook && json_obj_bool(o, "open", false)
	api_url := strings.trim_space(json_obj_str(o, "api_url", ""))

	path := ""
	pat := ""
	cmd := ""
	interval_secs := 0

	switch kind {
	case .Folder, .Git:
		path = strings.trim_space(json_obj_str(o, "path", ""))
		if strings.has_prefix(path, "~/") do path = fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), path[2:])
		path = strings.trim_right(path, "/")
		if len(path) == 0 || !path_abs(path) do return evr_err("missing_argument", "Pass path: the full path of the folder or repo.", "path")
		if !os.is_dir(path) do return evr_err("path_not_found", fmt.tprintf("“%s” isn't a folder.", path), "path")
		if kind == .Git && !os.exists(fmt.tprintf("%s/.git", path)) do return evr_err("not_a_repo", fmt.tprintf("“%s” isn't a git repo.", path), "path")
		for &s in cfg.sources do if s.kind == kind && s.path == path {
			return fmt.tprintf(`{{"ev":"mcp_result","ok":true,"source":%q,"already_connected":true}}`, s.name)
		}
		pat = strings.trim_space(json_obj_str(o, "pattern", ""))

	case .Command:
		cmd = strings.trim_space(json_obj_str(o, "command", ""))
		if len(cmd) == 0 do return evr_err("missing_argument", "Pass command: the shell command to run periodically.", "command")
		if len(cmd) > 4096 do return evr_err("invalid_argument", "command is at most 4096 characters.", "command")
		path = strings.trim_space(json_obj_str(o, "path", ""))
		if len(path) > 0 {
			if strings.has_prefix(path, "~/") do path = fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), path[2:])
			path = strings.trim_right(path, "/")
			if !path_abs(path) || !os.is_dir(path) do return evr_err("path_not_found", fmt.tprintf("“%s” isn't a folder.", path), "path")
		}
		interval_secs = clamp(json_obj_int(o, "interval_secs", 60), 5, 86400)

	case .Slack, .WhatsApp, .iMessage, .Telegram, .Obsidian, .GitHub, .Linear, .Sentry, .Vercel, .Webhook:
		// All fields already validated above.
	}

	name := strings.trim_space(json_obj_str(o, "name", ""))
	if len(name) == 0 {
		if kind == .Folder || kind == .Git {
			base := path
			if k := strings.last_index_byte(path, '/'); k >= 0 do base = path[k + 1:]
			name = evr_unique_source_name(cfg, fmt.tprintf("%s-%s", event_source_kind_str(kind), base))
		} else {
			name = evr_unique_source_name(cfg, event_source_kind_str(kind))
		}
	}
	if !evr_valid_source_name(name) {
		return evr_err("invalid_argument", "name must be 1–64 URL-safe characters without spaces or slashes.", "name")
	}
	if events_find_source_by_name(cfg, name) >= 0 {
		return evr_err("name_taken", fmt.tprintf("A source named “%s” exists; pass another name or pass source=%q to update it.", name, name), "name")
	}

	generated_secret := ""
	if events_kind_generates_secret(kind) && len(sec) == 0 && !open_unsigned {
		generated_secret = events_new_secret()
		sec = generated_secret
	}

	d.events.next_seq += 1
	src := Event_Source{
		id            = fmt.aprintf("src-%d-%d", diri_now_unix(), d.events.next_seq),
		name          = strings.clone(name),
		kind          = kind,
		enabled       = enabled,
		secret        = strings.clone(sec),
		open          = open_unsigned,
		app_token     = strings.clone(app_t),
		bot_token     = strings.clone(bot_t),
		api_token     = strings.clone(api_t),
		api_url       = strings.clone(api_url),
		path          = strings.clone(path),
		glob          = strings.clone(kind == .Folder ? (len(pat) > 0 ? pat : "*") : ""),
		interval_secs = interval_secs,
		status        = strings.clone("idle"),
	}
	if kind == .Command {
		evr_set_command_argv(&src.command_argv, cmd)
	}
	append(&cfg.sources, src)
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)
	setup_cards_reconcile_events(d)
	return evr_write_source_reply(d, &cfg.sources[len(cfg.sources) - 1], generated_secret)
}

@(private = "file")
evr_op_update_source :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	if bad_k, bad := evr_has_disallowed_secret_key(o); bad {
		return evr_err("invalid_argument", fmt.tprintf("Unsupported credential field “%s”. Use secret, app_token, bot_token, or api_token.", bad_k), bad_k)
	}
	src_q := strings.trim_space(json_obj_str(o, "source", ""))
	name, rerr := evr_resolve_source(d, src_q, false)
	if len(rerr) > 0 do return rerr
	idx := events_find_source_by_name(&d.events.config, name)
	if idx < 0 do return evr_err("source_not_found", fmt.tprintf("No source named “%s”.", src_q), "source")

	sec, has_sec, sec_err := evr_validate_cred(o, "secret")
	if len(sec_err) > 0 do return sec_err
	app_t, has_app, app_err := evr_validate_cred(o, "app_token")
	if len(app_err) > 0 do return app_err
	bot_t, has_bot, bot_err := evr_validate_cred(o, "bot_token")
	if len(bot_err) > 0 do return bot_err
	api_t, has_api, api_err := evr_validate_cred(o, "api_token")
	if len(api_err) > 0 do return api_err

	if v, has := o["on"]; has {
		if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "on must be true or false.", "on")
	}
	if v, has := o["open"]; has {
		if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "open must be true or false.", "open")
	}
	if v, has := o["rotate_secret"]; has {
		if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "rotate_secret must be true or false.", "rotate_secret")
	}
	if v, has := o["api_url"]; has {
		if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", "api_url must be a string.", "api_url")
	}
	if v, has := o["pattern"]; has {
		if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", "pattern must be a string.", "pattern")
	}
	if v, has := o["command"]; has {
		if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", "command must be a string.", "command")
	}

	s := &d.events.config.sources[idx]
	set :: proc(dst: ^string, v: string) {
		delete(dst^)
		dst^ = strings.clone(v)
	}

	rotate := json_obj_bool(o, "rotate_secret", false)
	if rotate && !events_kind_generates_secret(s.kind) {
		return evr_err("invalid_argument", "rotate_secret is only for github and webhook sources (other providers generate their own signing secret).", "rotate_secret")
	}
	if "open" in o && s.kind != .Webhook {
		return evr_err("invalid_argument", "open is only supported on generic webhook sources.", "open")
	}

	generated_secret := ""
	if rotate {
		generated_secret = events_new_secret()
		set(&s.secret, generated_secret)
		s.open = false
	} else if has_sec {
		set(&s.secret, sec)
	}
	if has_app do set(&s.app_token, app_t)
	if has_bot do set(&s.bot_token, bot_t)
	if has_api do set(&s.api_token, api_t)
	if v, has := o["api_url"]; has do set(&s.api_url, strings.trim_space(v.(json.String)))
	if "on" in o do s.enabled = json_obj_bool(o, "on", s.enabled)
	if "open" in o && s.kind == .Webhook do s.open = json_obj_bool(o, "open", s.open)
	if v, has := o["pattern"]; has && s.kind == .Folder {
		p := strings.trim_space(v.(json.String))
		set(&s.glob, len(p) > 0 ? p : "*")
	}
	if v, has := o["command"]; has && s.kind == .Command {
		cmd := strings.trim_space(v.(json.String))
		if len(cmd) == 0 || len(cmd) > 4096 do return evr_err("invalid_argument", "command must be 1–4096 characters.", "command")
		evr_set_command_argv(&s.command_argv, cmd)
	}
	if "interval_secs" in o && s.kind == .Command {
		s.interval_secs = clamp(json_obj_int(o, "interval_secs", s.interval_secs), 5, 86400)
	}

	// If Slack credentials changed while Socket Mode was active for this source, restart it cleanly.
	if s.kind == .Slack && (has_app || has_bot || has_sec) && d.events.slack_active && d.events.slack_source_name == s.name && !d.events.disable_spawn_in_tests {
		diri_slack_socket_stop()
		d.events.slack_active = false
		delete(d.events.slack_source_name)
		d.events.slack_source_name = ""
	}

	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)
	setup_cards_reconcile_events(d)
	return evr_write_source_reply(d, s, generated_secret)
}

@(private = "file")
evr_op_delete_source :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	src_q := strings.trim_space(json_obj_str(o, "source", ""))
	name, rerr := evr_resolve_source(d, src_q, false)
	if len(rerr) > 0 do return rerr
	idx := events_find_source_by_name(&d.events.config, name)
	if idx < 0 do return evr_err("source_not_found", fmt.tprintf("No source named “%s”.", src_q), "source")

	orphaned := 0
	for &r in d.events.config.routes do if r.source_name == name do orphaned += 1
	event_source_destroy(&d.events.config.sources[idx])
	ordered_remove(&d.events.config.sources, idx)
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"deleted":`)
	json_write_str(&sb, name)
	if orphaned > 0 {
		fmt.sbprintf(&sb, `,"remaining_routes":%d`, orphaned)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
evr_op_test_source :: proc(d: ^Daemon, o: json.Object) -> string {
	if err := evr_check_not_tainted(d, o); len(err) > 0 do return err
	src_q := strings.trim_space(json_obj_str(o, "source", ""))
	name, rerr := evr_resolve_source(d, src_q, false)
	if len(rerr) > 0 do return rerr
	idx := events_find_source_by_name(&d.events.config, name)
	if idx < 0 do return evr_err("source_not_found", fmt.tprintf("No source named “%s”.", src_q), "source")
	s := &d.events.config.sources[idx]
	dispatched, ev_type := events_emit_synthetic_test(d, event_source_kind_str(s.kind), s.name)
	daemon_broadcast_events_state(d)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"source":`)
	json_write_str(&sb, s.name)
	strings.write_string(&sb, `,"event":`)
	json_write_str(&sb, ev_type)
	fmt.sbprintf(&sb, `,"dispatched":%d`, dispatched)
	if dispatched == 0 {
		strings.write_string(&sb, `,"note":"No enabled route matched the test event. Check diri_list_routes."`)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// The daemon's evr_* ops (daemon.odin routes them here). Returns the reply line.
events_mcp_handle_op :: proc(d: ^Daemon, op: string, o: json.Object) -> string {
	switch op {
	case "evr_sources":       return evr_op_sources(d)
	case "evr_routes":        return evr_op_routes(d)
	case "evr_upsert":        return evr_op_upsert(d, o)
	case "evr_delete":        return evr_op_delete(d, o)
	case "evr_runs":          return evr_op_runs(d, o)
	case "evr_connect":       return evr_op_connect(d, o)
	case "evr_update_source": return evr_op_update_source(d, o)
	case "evr_delete_source": return evr_op_delete_source(d, o)
	case "evr_test_source":   return evr_op_test_source(d, o)
	}
	return evr_err("unknown_op", "Unknown events op")
}

// ── MCP side ────────────────────────────────────────────────────────────────

// One evr_* op to the daemon (or the in-process one in tests).
@(private = "file")
evr_mcp_call :: proc(srv: ^Mcp_Server, op_json: string, allocator: mem.Allocator) -> (string, bool) {
	if srv.direct_daemon != nil {
		v, err := json.parse_string(op_json, allocator = context.temp_allocator)
		if err != .None do return strings.clone(`{"code":"invalid_argument","message":"Invalid arguments"}`, allocator), true
		o, _ := v.(json.Object)
		return strings.clone(events_mcp_handle_op(srv.direct_daemon, json_obj_str(o, "op", ""), o), allocator), false
	}
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return fmt.aprintf(`{{"code":"diri_unreachable","message":"Diri isn't running"}}`, allocator = allocator), true
	defer diri_fd_close(fd)
	_ = daemon_send_line(fd, GREET_QUIET_LINE) // daemon_greet.odin
	if !daemon_send_line(fd, op_json) do return strings.clone(`{"code":"diri_unreachable","message":"Couldn't reach Diri"}`, allocator), true
	if line, ok := mcp_result_await(fd, allocator); ok do return line, false
	return strings.clone(`{"code":"diri_unreachable","message":"Diri didn't answer"}`, allocator), true
}

// The reply as the tool's result: the error object on failure, else the reply without its "ev".
@(private = "file")
evr_mcp_result :: proc(reply: string, failed: bool, allocator: mem.Allocator) -> (string, bool) {
	if failed do return reply, true
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err != .None do return reply, false
	o, is_o := v.(json.Object)
	if !is_o do return reply, false
	if !json_obj_bool(o, "ok", true) {
		delete(reply, allocator)
		if eo, has := o["error"]; has {
			if s, is_s := eo.(json.String); is_s {
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"code":"failed","message":`)
				json_write_str(&sb, s)
				strings.write_byte(&sb, '}')
				return strings.clone(strings.to_string(sb), allocator), true
			}
			out, _ := json.marshal(eo, allocator = context.temp_allocator)
			return strings.clone(string(out), allocator), true
		}
		return strings.clone(`{"code":"failed","message":"Failed"}`, allocator), true
	}
	// Drop the wire's "ev" key; keep the rest as sent.
	if strings.has_prefix(reply, `{"ev":"mcp_result",`) {
		out := fmt.aprintf("{{%s", reply[len(`{"ev":"mcp_result",`):], allocator = allocator)
		delete(reply, allocator)
		return out, false
	}
	return reply, false
}

@(private = "file")
evr_tool :: proc(srv: ^Mcp_Server, op: string, args: json.Object, allocator: mem.Allocator, with_caller := false, allow_source_creds := false) -> (string, bool) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":`)
	json_write_str(&sb, op)
	if with_caller {
		strings.write_string(&sb, `,"caller_session_id":`)
		json_write_str(&sb, srv.caller_session_id)
	}
	for k, v in args {
		if k == "op" || k == "caller_session_id" do continue
		strings.write_byte(&sb, ',')
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		// Strip disallowed secret-looking keys so route ops refuse them unread.
		if evr_key_looks_secret(k) && !(allow_source_creds && evr_is_source_cred_key(k)) {
			strings.write_string(&sb, "null")
			continue
		}
		out, merr := json.marshal(v, allocator = context.temp_allocator)
		if merr != nil {
			strings.write_string(&sb, "null")
		} else {
			strings.write_string(&sb, string(out))
		}
	}
	strings.write_byte(&sb, '}')
	reply, failed := evr_mcp_call(srv, strings.to_string(sb), allocator)
	return evr_mcp_result(reply, failed, allocator)
}

// Tool names → evr_* ops (mcp_diri.odin dispatches here).
events_mcp_dispatch :: proc(srv: ^Mcp_Server, tool: string, args: json.Object, allocator: mem.Allocator) -> (result: string, is_error: bool, handled: bool) {
	switch tool {
	case "diri_list_event_sources", "list_event_sources":
		r, e := evr_tool(srv, "evr_sources", args, allocator)
		return r, e, true
	case "diri_list_routes", "list_routes":
		r, e := evr_tool(srv, "evr_routes", args, allocator)
		return r, e, true
	case "diri_create_route", "create_route":
		if "route_id" in args {
			return strings.clone(`{"code":"invalid_argument","message":"To change a route, use diri_update_route.","field":"route_id"}`, allocator), true, true
		}
		r, e := evr_tool(srv, "evr_upsert", args, allocator, true)
		return r, e, true
	case "diri_update_route", "update_route":
		if len(strings.trim_space(json_obj_str(args, "route_id", ""))) == 0 {
			return strings.clone(`{"code":"missing_argument","message":"Pass route_id from diri_list_routes.","field":"route_id"}`, allocator), true, true
		}
		r, e := evr_tool(srv, "evr_upsert", args, allocator, true)
		return r, e, true
	case "diri_delete_route", "delete_route":
		r, e := evr_tool(srv, "evr_delete", args, allocator, true)
		return r, e, true
	case "diri_list_route_runs", "list_route_runs":
		r, e := evr_tool(srv, "evr_runs", args, allocator)
		return r, e, true
	case "diri_connect_source", "connect_source":
		// Passing `source` updates an existing source; otherwise creates a new one.
		op := len(strings.trim_space(json_obj_str(args, "source", ""))) > 0 ? "evr_update_source" : "evr_connect"
		r, e := evr_tool(srv, op, args, allocator, true, true)
		return r, e, true
	case "diri_update_event_source", "update_event_source":
		r, e := evr_tool(srv, "evr_update_source", args, allocator, true, true)
		return r, e, true
	case "diri_delete_event_source", "delete_event_source":
		r, e := evr_tool(srv, "evr_delete_source", args, allocator, true)
		return r, e, true
	case "diri_test_event_source", "test_event_source":
		r, e := evr_tool(srv, "evr_test_source", args, allocator, true)
		return r, e, true
	}
	return "", false, false
}
