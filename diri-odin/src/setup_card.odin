package diri

// Unified integration discovery (`diri_integrations_search`), non-blocking inline setup cards
// (`diri_request_setup`), inline chat rendering/hit-testing, and automatic resume wake-up when
// an integration becomes ready (from the inline card OR from Settings › MCP / Settings › Events).
//
// Security boundaries:
// - Read discovery (`diri_integrations_search`) never returns OAuth tokens, signing secrets,
//   API keys, headers, env values, or local command arguments.
// - Secret-looking keys in MCP arguments are refused unread (matching `events_mcp.odin`).
// - Tainted sessions (`th.tainted`) cannot request setup cards or modify integrations.
// - Inline card actions (`setup_card_action`) are accepted only from connected app clients.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"

// ── Data model (additive on Store_Thread) ────────────────────────────────────

Setup_Card_State :: enum u8 {
	Pending,
	Connecting,
	Connected,
	Failed,
	Dismissed,
}

Setup_Card_Needs :: enum u8 {
	Install, // not yet configured: "Install and connect" (if oauth) or "Install"
	Connect, // configured but needs OAuth sign-in or credentials: "Connect"
	Enable,  // configured but disabled: "Turn on"
}

Setup_Card :: struct {
	id:             string,
	integration_id: string, // normalized preset key / server slug / event kind / source name
	name:           string, // human display name ("Linear", "Slack", …)
	kind:           string, // "mcp" | "event"
	server_id:      string, // configured Mcpx_Server.id if known
	source_name:    string, // configured Event_Source.name if known
	needs:          Setup_Card_Needs,
	oauth:          bool,
	reason:         string, // agent's 1-sentence plain reason
	state:          Setup_Card_State,
	error_msg:      string, // short plain error when state == .Failed
	after_msg:      int,    // message index in th.messages this card follows (-1 = trailing)
	created_at:     i64,
	resumed:        bool,   // true once auto-resume wake-up has been dispatched
}

setup_card_state_str :: proc(st: Setup_Card_State) -> string {
	switch st {
	case .Pending:    return "pending"
	case .Connecting: return "connecting"
	case .Connected:  return "connected"
	case .Failed:     return "failed"
	case .Dismissed:  return "dismissed"
	}
	return "pending"
}

setup_card_state_from_str :: proc(s: string) -> Setup_Card_State {
	switch s {
	case "connecting": return .Connecting
	case "connected":  return .Connected
	case "failed":     return .Failed
	case "dismissed":  return .Dismissed
	}
	return .Pending
}

setup_card_needs_str :: proc(n: Setup_Card_Needs) -> string {
	switch n {
	case .Install: return "install"
	case .Connect: return "connect"
	case .Enable:  return "enable"
	}
	return "install"
}

setup_card_needs_from_str :: proc(s: string) -> Setup_Card_Needs {
	switch s {
	case "connect": return .Connect
	case "enable":  return .Enable
	}
	return .Install
}

setup_card_destroy :: proc(c: ^Setup_Card) {
	delete(c.id)
	delete(c.integration_id)
	delete(c.name)
	delete(c.kind)
	delete(c.server_id)
	delete(c.source_name)
	delete(c.reason)
	delete(c.error_msg)
	c^ = {}
}

setup_cards_thread_destroy :: proc(t: ^Store_Thread) {
	for &c in t.setup_cards do setup_card_destroy(&c)
	delete(t.setup_cards)
	t.setup_cards = nil
}

setup_cards_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	if len(t.setup_cards) == 0 do return
	strings.write_string(sb, `,"setup_cards":[`)
	for &c, i in t.setup_cards {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"id":`)
		json_write_str(sb, c.id)
		strings.write_string(sb, `,"integration_id":`)
		json_write_str(sb, c.integration_id)
		strings.write_string(sb, `,"name":`)
		json_write_str(sb, c.name)
		strings.write_string(sb, `,"kind":`)
		json_write_str(sb, c.kind)
		if len(c.server_id) > 0 {
			strings.write_string(sb, `,"server_id":`)
			json_write_str(sb, c.server_id)
		}
		if len(c.source_name) > 0 {
			strings.write_string(sb, `,"source_name":`)
			json_write_str(sb, c.source_name)
		}
		strings.write_string(sb, `,"needs":`)
		json_write_str(sb, setup_card_needs_str(c.needs))
		fmt.sbprintf(sb, `,"oauth":%v,"reason":`, c.oauth)
		json_write_str(sb, c.reason)
		strings.write_string(sb, `,"state":`)
		json_write_str(sb, setup_card_state_str(c.state))
		if len(c.error_msg) > 0 {
			strings.write_string(sb, `,"error_msg":`)
			json_write_str(sb, c.error_msg)
		}
		fmt.sbprintf(sb, `,"after_msg":%d,"created_at":%d`, c.after_msg, c.created_at)
		if c.resumed do strings.write_string(sb, `,"resumed":true`)
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

setup_cards_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	sv, ok := tobj["setup_cards"]
	if !ok do return
	arr, is_a := sv.(json.Array)
	if !is_a do return
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		id := json_obj_str(o, "id", "")
		if len(id) == 0 do continue
		append(&th.setup_cards, Setup_Card{
			id             = strings.clone(id),
			integration_id = strings.clone(json_obj_str(o, "integration_id", "")),
			name           = strings.clone(json_obj_str(o, "name", "")),
			kind           = strings.clone(json_obj_str(o, "kind", "mcp")),
			server_id      = strings.clone(json_obj_str(o, "server_id", "")),
			source_name    = strings.clone(json_obj_str(o, "source_name", "")),
			needs          = setup_card_needs_from_str(json_obj_str(o, "needs", "install")),
			oauth          = json_obj_bool(o, "oauth", false),
			reason         = strings.clone(json_obj_str(o, "reason", "")),
			state          = setup_card_state_from_str(json_obj_str(o, "state", "pending")),
			error_msg      = strings.clone(json_obj_str(o, "error_msg", "")),
			after_msg      = json_obj_int(o, "after_msg", -1),
			created_at     = json_obj_i64(o, "created_at", 0),
			resumed        = json_obj_bool(o, "resumed", false),
		})
	}
}

// ── Unified Integration Catalog ──────────────────────────────────────────────

@(private = "file")
Catalog_Builtin :: struct {
	id:          string,
	name:        string,
	has_mcp:     bool,
	has_event:   bool,
	event_kind:  Event_Source_Kind,
	oauth:       bool,
	description: string,
}

@(private = "file")
SETUP_CATALOG := [?]Catalog_Builtin{
	{id = "slack",   name = "Slack",   has_mcp = true,  has_event = true,  event_kind = .Slack,   oauth = true,  description = "Channels, messages, mentions, and workspace tools"},
	{id = "linear",  name = "Linear",  has_mcp = true,  has_event = true,  event_kind = .Linear,  oauth = true,  description = "Issues, projects, comments, and webhook events"},
	{id = "github",  name = "GitHub",  has_mcp = true,  has_event = true,  event_kind = .GitHub,  oauth = false, description = "Repositories, pull requests, issues, and webhooks"},
	{id = "sentry",  name = "Sentry",  has_mcp = true,  has_event = true,  event_kind = .Sentry,  oauth = true,  description = "Errors, stack traces, issues, and alert webhooks"},
	{id = "vercel",  name = "Vercel",  has_mcp = true,  has_event = true,  event_kind = .Vercel,  oauth = true,  description = "Deployments, logs, projects, and build webhooks"},
	{id = "notion",  name = "Notion",  has_mcp = true,  has_event = false,                        oauth = true,  description = "Pages, databases, and workspace docs"},
	{id = "posthog", name = "PostHog", has_mcp = true,  has_event = false,                        oauth = true,  description = "Product analytics, feature flags, and insights"},
	{id = "webhook", name = "Webhook", has_mcp = false, has_event = true,  event_kind = .Webhook, oauth = false, description = "Incoming HTTP webhook triggers"},
	{id = "folder",  name = "Folder",  has_mcp = false, has_event = true,  event_kind = .Folder,  oauth = false, description = "Watch a local folder for file changes"},
	{id = "git",     name = "Git",     has_mcp = false, has_event = true,  event_kind = .Git,     oauth = false, description = "Watch a git repository for commits and branches"},
	{id = "command", name = "Command", has_mcp = false, has_event = true,  event_kind = .Command, oauth = false, description = "Run a shell command on an interval"},
}

Setup_Integration_Info :: struct {
	id:          string,
	name:        string,
	kind:        string, // "mcp" | "event" | "both"
	status:      string, // "ready" | "needs_install" | "needs_connect" | "disabled"
	cap_tools:   bool,
	cap_events:  bool,
	cap_oauth:   bool,
	description: string,
	server_id:   string, // matching configured MCP server id, if any
	server_slug: string,
	source_name: string, // matching configured Event_Source name, if any
	mcp_status:  string,
	ev_status:   string,
}

@(private = "file")
setup_secret_key :: proc(k: string) -> bool {
	low := strings.to_lower(k, context.temp_allocator)
	if low == "token" || low == "secret" || low == "password" || low == "api_key" || low == "key" ||
	   low == "headers" || low == "env" || low == "authorization" {
		return true
	}
	return strings.contains(low, "token") || strings.contains(low, "secret") || strings.contains(low, "password")
}

@(private = "file")
setup_has_secret_key :: proc(o: json.Object) -> bool {
	for k, _ in o do if setup_secret_key(k) do return true
	return false
}

@(private = "file")
setup_err :: proc(code, message: string, field := "") -> string {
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

// Computes the integration status for one configured Mcpx_Server (caller must NOT hold g_mcpx.mu).
@(private = "file")
setup_mcp_server_status :: proc(srv: ^Mcpx_Server, has_oauth_token, has_headers: bool) -> string {
	if !srv.enabled do return "disabled"
	up_st := Mcpx_Status.Idle
	if up := mcpx_up_find(srv.id); up != nil {
		up_st, _, _ = mcpx_up_status(up)
	}
	if srv.auth == .OAuth {
		if !has_oauth_token || up_st == .Sign_In do return "needs_connect"
		return "ready"
	}
	if srv.auth == .Headers {
		if !has_headers && len(srv.secret_keys) == 0 do return "needs_connect"
		return "ready"
	}
	// Auth == .None: local stdio or unauthenticated remote (unless upstream returned 401 Sign_In).
	if up_st == .Sign_In do return "needs_connect"
	return "ready"
}

@(private = "file")
setup_event_source_status :: proc(d: ^Daemon, s: ^Event_Source) -> string {
	if !s.enabled do return "disabled"
	if _, needs := events_source_fixit(s, .EN); needs do return "needs_connect"
	if s.status == "error" do return "needs_connect"
	return "ready"
}

@(private = "file")
setup_combine_status :: proc(mcp_st, ev_st: string) -> string {
	if mcp_st == "ready" || ev_st == "ready" do return "ready"
	if mcp_st == "needs_connect" || ev_st == "needs_connect" do return "needs_connect"
	if mcp_st == "disabled" || ev_st == "disabled" do return "disabled"
	return "needs_install"
}

@(private = "file")
setup_srv_matches_builtin :: proc(srv: ^Mcpx_Server, id: string) -> bool {
	if strings.equal_fold(srv.preset, id) do return true
	if strings.equal_fold(srv.slug, id) || strings.equal_fold(srv.name, id) do return true
	if len(srv.url) > 0 {
		if p, has := mcpx_preset_by_url(srv.url); has && p.key == id do return true
	}
	return false
}

// Snapshots the current unified integration list into `context.temp_allocator`.
setup_collect_integrations :: proc(d: ^Daemon, allocator := context.temp_allocator) -> []Setup_Integration_Info {
	Mcp_Snap :: struct {
		srv:             Mcpx_Server,
		has_oauth_token: bool,
		has_headers:     bool,
		matched:         bool,
	}
	mcps := make([dynamic]Mcp_Snap, 0, 8, context.temp_allocator)
	s := &g_mcpx
	if s.loaded {
		sync.mutex_lock(&s.mu)
		for &srv in s.cfg.servers {
			sec := mcpx_secret_for(&s.secrets, srv.id)
			append(&mcps, Mcp_Snap{
				srv             = mcpx_server_clone(srv, context.temp_allocator),
				has_oauth_token = sec != nil && len(sec.token.access) > 0,
				has_headers     = sec != nil && len(sec.headers) > 0,
			})
		}
		sync.mutex_unlock(&s.mu)
	}

	ev_srcs := d.events.config.sources[:]
	ev_matched := make([]bool, len(ev_srcs), context.temp_allocator)

	out := make([dynamic]Setup_Integration_Info, 0, len(SETUP_CATALOG) + len(mcps) + len(ev_srcs), allocator)

	// 1. Built-in catalog entries enriched by configured MCP servers and event sources.
	for b in SETUP_CATALOG {
		info := Setup_Integration_Info{
			id          = b.id,
			name        = b.name,
			kind        = b.has_mcp && b.has_event ? "both" : (b.has_mcp ? "mcp" : "event"),
			cap_tools   = b.has_mcp,
			cap_events  = b.has_event,
			cap_oauth   = b.oauth,
			description = b.description,
			mcp_status  = b.has_mcp ? "needs_install" : "",
			ev_status   = b.has_event ? "needs_install" : "",
		}
		if b.has_mcp {
			// Prefer the best matching configured server (ready > needs_connect > disabled).
			best_idx := -1
			best_rank := -1
			for &m, mi in mcps {
				if !setup_srv_matches_builtin(&m.srv, b.id) do continue
				st := setup_mcp_server_status(&m.srv, m.has_oauth_token, m.has_headers)
				rank := st == "ready" ? 3 : (st == "needs_connect" ? 2 : 1)
				if rank > best_rank {
					best_rank = rank
					best_idx = mi
				}
			}
			if best_idx >= 0 {
				m := &mcps[best_idx]
				m.matched = true
				info.mcp_status = setup_mcp_server_status(&m.srv, m.has_oauth_token, m.has_headers)
				info.server_id = strings.clone(m.srv.id, allocator)
				info.server_slug = strings.clone(m.srv.slug, allocator)
				info.cap_oauth = m.srv.auth == .OAuth
			}
		}
		if b.has_event {
			best_ei := -1
			best_rank := -1
			for &es, ei in ev_srcs {
				if es.kind != b.event_kind do continue
				st := setup_event_source_status(d, &es)
				rank := st == "ready" ? 3 : (st == "needs_connect" ? 2 : 1)
				if rank > best_rank {
					best_rank = rank
					best_ei = ei
				}
			}
			if best_ei >= 0 {
				ev_matched[best_ei] = true
				info.ev_status = setup_event_source_status(d, &ev_srcs[best_ei])
				info.source_name = strings.clone(ev_srcs[best_ei].name, allocator)
			}
		}
		if b.has_mcp && b.has_event {
			info.status = setup_combine_status(info.mcp_status, info.ev_status)
		} else if b.has_mcp {
			info.status = info.mcp_status
		} else {
			info.status = info.ev_status
		}
		append(&out, info)
	}

	// 2. Remaining configured MCP servers (custom servers or extra workspaces of a preset).
	for &m in mcps {
		if m.matched do continue
		st := setup_mcp_server_status(&m.srv, m.has_oauth_token, m.has_headers)
		desc := len(m.srv.url) > 0 ? fmt.aprintf("MCP server · %s", url_host(m.srv.url), allocator = allocator) : "Local MCP server"
		append(&out, Setup_Integration_Info{
			id          = strings.clone(m.srv.slug, allocator),
			name        = strings.clone(m.srv.name, allocator),
			kind        = "mcp",
			status      = st,
			cap_tools   = true,
			cap_events  = false,
			cap_oauth   = m.srv.auth == .OAuth,
			description = desc,
			server_id   = strings.clone(m.srv.id, allocator),
			server_slug = strings.clone(m.srv.slug, allocator),
			mcp_status  = st,
		})
	}

	// 3. Remaining configured event sources (e.g. second Slack workspace or named webhook/folder).
	for &es, ei in ev_srcs {
		if ev_matched[ei] do continue
		st := setup_event_source_status(d, &es)
		append(&out, Setup_Integration_Info{
			id          = strings.clone(es.name, allocator),
			name        = strings.clone(es.name, allocator),
			kind        = "event",
			status      = st,
			cap_tools   = false,
			cap_events  = true,
			cap_oauth   = false,
			description = fmt.aprintf("%s event source", event_source_kind_label(es.kind), allocator = allocator),
			source_name = strings.clone(es.name, allocator),
			ev_status   = st,
		})
	}

	return out[:]
}

@(private = "file")
setup_matches_query :: proc(it: ^Setup_Integration_Info, q: string) -> bool {
	if len(q) == 0 do return true
	return contains_ci(it.id, q) || contains_ci(it.name, q) || contains_ci(it.description, q) || contains_ci(it.kind, q)
}

@(private = "file")
setup_find_integration :: proc(items: []Setup_Integration_Info, raw: string) -> (^Setup_Integration_Info, bool) {
	q := strings.trim_space(raw)
	if len(q) == 0 do return nil, false
	for &it in items {
		if strings.equal_fold(it.id, q) || strings.equal_fold(it.name, q) ||
		   (len(it.server_id) > 0 && it.server_id == q) ||
		   (len(it.server_slug) > 0 && strings.equal_fold(it.server_slug, q)) ||
		   (len(it.source_name) > 0 && strings.equal_fold(it.source_name, q)) {
			return &it, true
		}
	}
	return nil, false
}

@(private = "file")
setup_clean_reason :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	s, _ = strings.replace_all(s, "\r\n", " ", context.temp_allocator)
	s, _ = strings.replace_all(s, "\n", " ", context.temp_allocator)
	s, _ = strings.replace_all(s, "\r", " ", context.temp_allocator)
	s = strings.trim_space(s)
	if len(s) > 240 {
		k := 240
		for k > 0 && (s[k] & 0xC0) == 0x80 do k -= 1
		s = fmt.tprintf("%s…", strings.trim_space(s[:k]))
	}
	return strings.clone(s, allocator)
}

// ── Daemon MCP Op Handlers ───────────────────────────────────────────────────

@(private = "file")
setup_op_search :: proc(d: ^Daemon, o: json.Object) -> string {
	if setup_has_secret_key(o) {
		return setup_err("tokens_not_accepted", "Integration search does not accept tokens or secrets.")
	}
	q := strings.trim_space(json_obj_str(o, "query", ""))
	items := setup_collect_integrations(d, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"integrations":[`)
	n := 0
	for &it in items {
		if !setup_matches_query(&it, q) do continue
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, it.id)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, it.name)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, it.kind)
		strings.write_string(&sb, `,"status":`)
		json_write_str(&sb, it.status)
		fmt.sbprintf(&sb, `,"capabilities":{{"tools":%v,"events":%v,"oauth":%v}},"description":`, it.cap_tools, it.cap_events, it.cap_oauth)
		json_write_str(&sb, it.description)
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"count":%d}`, n)
	return strings.to_string(sb)
}

@(private = "file")
setup_op_request :: proc(d: ^Daemon, o: json.Object) -> string {
	context.allocator = runtime.heap_allocator()
	if setup_has_secret_key(o) {
		return setup_err("tokens_not_accepted", "Setup requests do not accept tokens or secrets; the user signs in directly.")
	}

	cid := strings.trim_space(json_obj_str(o, "caller_session_id", ""))
	tidx := -1
	if len(cid) > 0 {
		tidx = store_find_thread(&d.state, cid)
		if tidx >= 0 && d.state.threads[tidx].tainted {
			return setup_err("tainted_session", "Sessions started by an untrusted external event can't request or modify integrations.")
		}
	}

	integ_q := strings.trim_space(json_obj_str(o, "integration", ""))
	if len(integ_q) == 0 {
		return setup_err("missing_argument", "Pass integration (an id or name from diri_integrations_search).", "integration")
	}
	reason_raw := json_obj_str(o, "reason", "")
	reason := setup_clean_reason(reason_raw, context.temp_allocator)
	if len(reason) == 0 {
		return setup_err("missing_argument", "Pass reason: one short plain sentence explaining why you need this integration.", "reason")
	}

	req_kind := strings.to_lower(strings.trim_space(json_obj_str(o, "kind", "")), context.temp_allocator)
	if len(req_kind) > 0 && req_kind != "mcp" && req_kind != "event" {
		return setup_err("invalid_argument", `kind must be "mcp" or "event".`, "kind")
	}

	items := setup_collect_integrations(d, context.temp_allocator)
	it, found := setup_find_integration(items, integ_q)
	if !found {
		return setup_err("integration_not_found", fmt.tprintf("No integration named “%s”. Call diri_integrations_search to see available integrations.", integ_q), "integration")
	}

	// Pick target kind ("mcp" or "event") and its status.
	target_kind := "mcp"
	target_status := it.status
	if req_kind == "event" {
		if !it.cap_events {
			return setup_err("invalid_argument", fmt.tprintf("%s does not support event sources.", it.name), "kind")
		}
		target_kind = "event"
		target_status = it.ev_status
	} else if req_kind == "mcp" {
		if !it.cap_tools {
			return setup_err("invalid_argument", fmt.tprintf("%s is an event source, not an MCP server.", it.name), "kind")
		}
		target_kind = "mcp"
		target_status = it.mcp_status
	} else if it.kind == "event" {
		target_kind = "event"
		target_status = it.ev_status
	} else if it.kind == "both" {
		// Default to MCP tools for "both" integrations, unless MCP is already ready and events isn't.
		target_kind = "mcp"
		target_status = it.mcp_status
	} else {
		target_kind = "mcp"
		target_status = it.mcp_status
	}

	// Already ready: no card shown, return immediately.
	if target_status == "ready" {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"outcome":"ready","integration":`)
		json_write_str(&sb, it.id)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, it.name)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, target_kind)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}

	needs: Setup_Card_Needs = .Install
	needs_str := "install"
	switch target_status {
	case "needs_connect":
		needs = .Connect
		needs_str = "connect"
	case "disabled":
		needs = .Enable
		needs_str = "enable"
	case:
		needs = .Install
		needs_str = "install"
	}

	// Deduplicate per (session, integration, kind) and attach/update the card on the calling thread.
	card_id := ""
	deduped := false
	if tidx >= 0 {
		th := &d.state.threads[tidx]
		for &existing in th.setup_cards {
			if existing.state == .Connected || existing.state == .Dismissed do continue
			if strings.equal_fold(existing.integration_id, it.id) && existing.kind == target_kind {
				// Update existing active card in place rather than stacking a duplicate.
				replace_str(&existing.reason, reason)
				replace_str(&existing.server_id, it.server_id)
				replace_str(&existing.source_name, it.source_name)
				existing.needs = needs
				existing.oauth = target_kind == "mcp" && it.cap_oauth
				if existing.state == .Failed {
					existing.state = .Pending
					replace_str(&existing.error_msg, "")
				}
				card_id = strings.clone(existing.id, context.temp_allocator)
				deduped = true
				break
			}
		}
		if !deduped {
			d.next_seq += 1
			cid_str := fmt.aprintf("sc-%d-%d", diri_now_unix(), d.next_seq)
			after_msg := -1
			if n := len(th.messages); n > 0 {
				after_msg = !th.messages[n - 1].from_user ? n - 1 : n
			}
			append(&th.setup_cards, Setup_Card{
				id             = cid_str,
				integration_id = strings.clone(it.id),
				name           = strings.clone(it.name),
				kind           = strings.clone(target_kind),
				server_id      = strings.clone(it.server_id),
				source_name    = strings.clone(it.source_name),
				needs          = needs,
				oauth          = target_kind == "mcp" && it.cap_oauth,
				reason         = strings.clone(reason),
				state          = .Pending,
				after_msg      = after_msg,
				created_at     = diri_now_unix(),
			})
			card_id = strings.clone(cid_str, context.temp_allocator)
		}
		th.updated_at = diri_now_unix()
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}

	sb := strings.builder_make(context.temp_allocator)
	if target_status == "disabled" {
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"outcome":"disabled","hint":"Turn it on in Settings › Integrations or click Turn on.","integration":`)
		json_write_str(&sb, it.id)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, it.name)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, target_kind)
		if len(card_id) > 0 {
			strings.write_string(&sb, `,"card_id":`)
			json_write_str(&sb, card_id)
		}
		if deduped do strings.write_string(&sb, `,"deduplicated":true`)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}

	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"outcome":"requested","needs":`)
	json_write_str(&sb, needs_str)
	strings.write_string(&sb, `,"integration":`)
	json_write_str(&sb, it.id)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, it.name)
	strings.write_string(&sb, `,"kind":`)
	json_write_str(&sb, target_kind)
	if len(card_id) > 0 {
		strings.write_string(&sb, `,"card_id":`)
		json_write_str(&sb, card_id)
	}
	if deduped do strings.write_string(&sb, `,"deduplicated":true`)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

setup_mcp_handle_op :: proc(d: ^Daemon, op: string, o: json.Object) -> string {
	switch op {
	case "setup_search":  return setup_op_search(d, o)
	case "setup_request": return setup_op_request(d, o)
	}
	return setup_err("unknown_op", "Unknown setup op")
}

// ── Daemon App Action Handler (user clicked the inline card) ─────────────────

setup_card_find :: proc(th: ^Store_Thread, card_id: string) -> ^Setup_Card {
	for &c in th.setup_cards do if c.id == card_id do return &c
	return nil
}

// Runs the real daemon MCP / OAuth / Event setup flow when the user clicks the inline card.
setup_card_handle_app_action :: proc(d: ^Daemon, obj: json.Object) {
	context.allocator = runtime.heap_allocator()
	tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
	cid := strings.trim_space(json_obj_str(obj, "card_id", ""))
	act := strings.trim_space(json_obj_str(obj, "action", "run"))
	tidx := store_find_thread(&d.state, tid)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if th.tainted do return
	c := setup_card_find(th, cid)
	if c == nil || c.state == .Connected do return

	switch act {
	case "dismiss":
		c.state = .Dismissed
		replace_str(&c.error_msg, "")
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return

	case "cancel":
		if c.state == .Connecting {
			c.state = .Pending
			replace_str(&c.error_msg, "")
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		return

	case "connecting":
		// Used when the app opened Settings › Events / MCP form for credentials so the card shows Connecting…
		if c.state == .Pending || c.state == .Failed {
			c.state = .Connecting
			replace_str(&c.error_msg, "")
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		return

	case "run":
		replace_str(&c.error_msg, "")
		if c.kind == "event" {
			setup_card_run_event(d, tidx, cid)
		} else {
			setup_card_run_mcp(d, tidx, cid)
		}
	}
}

@(private = "file")
setup_card_run_mcp :: proc(d: ^Daemon, tidx: int, card_id: string) {
	s := &g_mcpx
	if !s.loaded do mcpx_boot(diri_data_dir(context.temp_allocator))
	th := &d.state.threads[tidx]
	c := setup_card_find(th, card_id)
	if c == nil do return

	integ_id := strings.clone(c.integration_id, context.temp_allocator)
	srv_id := strings.clone(c.server_id, context.temp_allocator)

	// Locate an existing configured server (by server_id, preset, slug, or name).
	found_id := ""
	found_enabled := false
	found_auth := Mcpx_Auth.None
	found_has_tok := false
	found_has_hdr := false
	found_local := false
	sync.mutex_lock(&s.mu)
	srv: ^Mcpx_Server
	if len(srv_id) > 0 do srv = mcpx_find(&s.cfg, srv_id)
	if srv == nil do srv = mcpx_find_slug(&s.cfg, integ_id)
	if srv == nil {
		for &x in s.cfg.servers do if setup_srv_matches_builtin(&x, integ_id) {srv = &x; break}
	}
	if srv != nil {
		found_id = strings.clone(srv.id, context.temp_allocator)
		found_enabled = srv.enabled
		found_auth = srv.auth
		found_local = mcpx_is_local(srv)
		sec := mcpx_secret_for(&s.secrets, srv.id)
		found_has_tok = sec != nil && len(sec.token.access) > 0
		found_has_hdr = (sec != nil && len(sec.headers) > 0) || len(srv.secret_keys) > 0
	}
	sync.mutex_unlock(&s.mu)

	if len(found_id) == 0 {
		// Install preset via the real mcpx_upsert path.
		p, has_p := mcpx_preset(integ_id)
		if !has_p {
			c.state = .Failed
			replace_str(&c.error_msg, "Could not find this integration preset.")
			daemon_save_state(d)
			daemon_broadcast_state(d)
			return
		}
		if p.auth == .Headers {
			// Header-auth presets (e.g. GitHub PAT) are entered in Settings › MCP; mark Connecting while the user completes it.
			c.state = .Connecting
			daemon_save_state(d)
			daemon_broadcast_state(d)
			return
		}
		up_json := fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"preset":"%s"}}}}`, p.key)
		v, err := json.parse(transmute([]u8)up_json, allocator = context.temp_allocator)
		if err == .None {
			if o, ok := v.(json.Object); ok {
				_ = mcpx_daemon_handle_op(d, -1, "mcpx_upsert", o)
			}
		}
		sync.mutex_lock(&s.mu)
		for &x in s.cfg.servers do if setup_srv_matches_builtin(&x, integ_id) {
			found_id = strings.clone(x.id, context.temp_allocator)
			found_auth = x.auth
			found_enabled = x.enabled
			found_local = mcpx_is_local(&x)
			break
		}
		sync.mutex_unlock(&s.mu)
		if len(found_id) == 0 {
			c.state = .Failed
			replace_str(&c.error_msg, "Could not install this server.")
			daemon_save_state(d)
			daemon_broadcast_state(d)
			return
		}
		// Refresh pointer after mcpx_daemon_handle_op (may have reconciled).
		if c = setup_card_find(&d.state.threads[tidx], card_id); c == nil || c.state == .Connected do return
		replace_str(&c.server_id, found_id)
		c.state = .Connecting
		daemon_save_state(d)
		daemon_broadcast_state(d)
		if found_auth == .OAuth {
			_ = mcpx_gateway_start()
			if !d.events.disable_spawn_in_tests {
				mcpx_oauth_begin_async(found_id)
			}
		} else {
			if !d.events.disable_spawn_in_tests {
				mcpx_check_async(found_id)
			}
			setup_cards_reconcile_mcp(d)
		}
		return
	}

	// Existing server: enable it first if disabled.
	replace_str(&c.server_id, found_id)
	if !found_enabled {
		en_json := fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","enabled":true}}}}`, found_id)
		v, err := json.parse(transmute([]u8)en_json, allocator = context.temp_allocator)
		if err == .None {
			if o, ok := v.(json.Object); ok {
				_ = mcpx_daemon_handle_op(d, -1, "mcpx_upsert", o)
			}
		}
		// Reconcile inside mcpx_daemon_handle_op may already have marked it Connected + resumed!
		if c = setup_card_find(&d.state.threads[tidx], card_id); c == nil || c.state == .Connected do return
	}

	// If still needs OAuth sign-in, launch the real browser OAuth flow!
	if (found_auth == .OAuth && !found_has_tok) || (!found_local && found_auth == .None) {
		c.state = .Connecting
		daemon_save_state(d)
		daemon_broadcast_state(d)
		_ = mcpx_gateway_start()
		if found_auth == .OAuth {
			if !d.events.disable_spawn_in_tests {
				mcpx_oauth_begin_async(found_id)
			}
		} else {
			if !d.events.disable_spawn_in_tests {
				mcpx_check_async(found_id)
			}
			setup_cards_reconcile_mcp(d)
		}
		return
	}
	if found_auth == .Headers && !found_has_hdr {
		c.state = .Connecting
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return
	}
	// Already has credentials (local or already-authenticated): reconcile marks it Connected + wakes agent.
	setup_cards_reconcile_mcp(d)
}

@(private = "file")
setup_card_run_event :: proc(d: ^Daemon, tidx: int, card_id: string) {
	th := &d.state.threads[tidx]
	c := setup_card_find(th, card_id)
	if c == nil do return

	// Find matching event source by source_name or kind.
	src_idx := -1
	if len(c.source_name) > 0 {
		src_idx = events_find_source_by_name(&d.events.config, c.source_name)
	}
	if src_idx < 0 {
		if k, ok := event_source_kind_from_str(c.integration_id); ok {
			for &es, i in d.events.config.sources do if es.kind == k {src_idx = i; break}
		}
	}
	if src_idx >= 0 {
		es := &d.events.config.sources[src_idx]
		if !es.enabled {
			es.enabled = true
			events_sync_lazy_transports(&d.events)
			daemon_save_events_config(d)
			daemon_broadcast_events_state(d)
			setup_cards_reconcile_events(d)
			return
		}
	}
	// Otherwise the app opened Settings › Events for the user to finish entering credentials/path.
	c.state = .Connecting
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// ── Automatic Resume Wake-Up ─────────────────────────────────────────────────

Setup_Resume_Hook :: #type proc(d: ^Daemon, tidx: int, prompt: string, queued: bool)

// Deterministic test hook: when non-nil, records wake-up dispatch without spawning an external CLI.
g_setup_resume_test_hook: Setup_Resume_Hook

@(private = "file")
setup_wake_prompt :: proc(name, kind, slug: string, allocator := context.temp_allocator) -> string {
	if kind == "event" {
		return fmt.aprintf("%s event source is now connected. Continue where you left off.", name, allocator = allocator)
	}
	if len(slug) > 0 {
		return fmt.aprintf("%s is now connected. Continue where you left off (use diri_mcp_tools and diri_mcp_call with server %q if its tools aren't already loaded).", name, slug, allocator = allocator)
	}
	return fmt.aprintf("%s is now connected. Continue where you left off (use diri_mcp_tools and diri_mcp_call if its tools aren't already loaded).", name, allocator = allocator)
}

@(private = "file")
setup_dispatch_wake :: proc(d: ^Daemon, thread_id, name, kind, slug: string) {
	tidx := store_find_thread(&d.state, thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if th.archived || th.closed_bg || th.tainted do return

	prompt := setup_wake_prompt(name, kind, slug, context.temp_allocator)
	mid := len(th.model_id) > 0 ? th.model_id : (len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : DEFAULT_MODEL_ID)
	spec := model_spec_by_id(mid)
	cwd := th.cwd
	if len(cwd) == 0 && th.group_idx >= 0 && th.group_idx < len(d.state.groups) {
		cwd = d.state.groups[th.group_idx].path
	}

	if thread_working(th) {
		// Busy thread: queue as a follow-up so it runs cleanly once the active turn finishes.
		_ = daemon_enqueue_message(d, tidx, spec, prompt, cwd, nil)
		if g_setup_resume_test_hook != nil do g_setup_resume_test_hook(d, tidx, prompt, true)
		return
	}
	// Idle thread: resume immediately!
	if g_setup_resume_test_hook != nil {
		g_setup_resume_test_hook(d, tidx, prompt, false)
		return
	}
	_ = daemon_submit(d, tidx, spec, prompt, cwd, nil)
}

@(private = "file")
setup_has_active_cards :: proc(d: ^Daemon, kind: string) -> bool {
	for &th in d.state.threads {
		if th.archived || th.closed_bg do continue
		for &c in th.setup_cards {
			if c.kind == kind && (c.state == .Pending || c.state == .Connecting || c.state == .Failed) do return true
		}
	}
	return false
}

// Checks whether any pending/connecting MCP setup cards have transitioned to ready (or failed OAuth)
// and dispatches automatic wake-up prompts for newly connected cards.
setup_cards_reconcile_mcp :: proc(d: ^Daemon) {
	if d == nil || !setup_has_active_cards(d, "mcp") do return
	context.allocator = runtime.heap_allocator()

	Wake_Item :: struct {
		thread_id: string,
		name:      string,
		slug:      string,
	}
	wakes := make([dynamic]Wake_Item, 0, 4, context.temp_allocator)
	changed := false

	s := &g_mcpx
	for &th in d.state.threads {
		if th.archived || th.closed_bg || th.tainted do continue
		for &c in th.setup_cards {
			if c.kind != "mcp" do continue
			if c.state != .Pending && c.state != .Connecting && c.state != .Failed do continue

			// Find matching configured MCP server.
			srv_id := ""
			srv_slug := ""
			st := "needs_install"
			has_flow := false
			up_st := Mcpx_Status.Idle
			up_err := ""

			if s.loaded {
				sync.mutex_lock(&s.mu)
				srv: ^Mcpx_Server
				if len(c.server_id) > 0 do srv = mcpx_find(&s.cfg, c.server_id)
				if srv == nil do srv = mcpx_find_slug(&s.cfg, c.integration_id)
				if srv == nil {
					for &x in s.cfg.servers do if setup_srv_matches_builtin(&x, c.integration_id) {srv = &x; break}
				}
				if srv != nil {
					srv_id = strings.clone(srv.id, context.temp_allocator)
					srv_slug = strings.clone(srv.slug, context.temp_allocator)
					sec := mcpx_secret_for(&s.secrets, srv.id)
					has_tok := sec != nil && len(sec.token.access) > 0
					has_hdr := sec != nil && len(sec.headers) > 0
					for &fl in s.flows do if fl.server_id == srv.id {has_flow = true; break}
					srv_copy := mcpx_server_clone(srv^, context.temp_allocator)
					sync.mutex_unlock(&s.mu)
					st = setup_mcp_server_status(&srv_copy, has_tok, has_hdr)
					if up := mcpx_up_find(srv_id); up != nil do up_st, up_err, _ = mcpx_up_status(up)
				} else {
					sync.mutex_unlock(&s.mu)
				}
			}

			if len(srv_id) > 0 && c.server_id != srv_id {
				replace_str(&c.server_id, srv_id)
				changed = true
			}

			if st == "ready" {
				c.state = .Connected
				replace_str(&c.error_msg, "")
				changed = true
				if !c.resumed {
					c.resumed = true
					append(&wakes, Wake_Item{
						thread_id = strings.clone(th.id, context.temp_allocator),
						name      = strings.clone(c.name, context.temp_allocator),
						slug      = strings.clone(srv_slug, context.temp_allocator),
					})
				}
			} else if c.state == .Connecting && !has_flow && (up_st == .Sign_In || up_st == .Failed) && len(up_err) > 0 &&
				up_err != "Finish sign-in in your browser" && up_err != "Queued for sign-in" {
				c.state = .Failed
				replace_str(&c.error_msg, strings.trim_right(up_err, "."))
				changed = true
			}
		}
	}

	if changed {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	for w in wakes {
		setup_dispatch_wake(d, w.thread_id, w.name, "mcp", w.slug)
	}
}

// Checks whether any pending/connecting event-source setup cards have transitioned to ready
// and dispatches automatic wake-up prompts for newly connected cards.
setup_cards_reconcile_events :: proc(d: ^Daemon) {
	if d == nil || !setup_has_active_cards(d, "event") do return
	context.allocator = runtime.heap_allocator()

	Wake_Item :: struct {
		thread_id: string,
		name:      string,
	}
	wakes := make([dynamic]Wake_Item, 0, 4, context.temp_allocator)
	changed := false

	for &th in d.state.threads {
		if th.archived || th.closed_bg || th.tainted do continue
		for &c in th.setup_cards {
			if c.kind != "event" do continue
			if c.state != .Pending && c.state != .Connecting && c.state != .Failed do continue

			es: ^Event_Source
			if len(c.source_name) > 0 {
				if idx := events_find_source_by_name(&d.events.config, c.source_name); idx >= 0 {
					es = &d.events.config.sources[idx]
				}
			}
			if es == nil {
				if k, ok := event_source_kind_from_str(c.integration_id); ok {
					for &x in d.events.config.sources {
						if x.kind == k && setup_event_source_status(d, &x) == "ready" {
							es = &x
							break
						}
					}
				}
			}
			if es != nil && setup_event_source_status(d, es) == "ready" {
				if c.source_name != es.name do replace_str(&c.source_name, es.name)
				c.state = .Connected
				replace_str(&c.error_msg, "")
				changed = true
				if !c.resumed {
					c.resumed = true
					append(&wakes, Wake_Item{
						thread_id = strings.clone(th.id, context.temp_allocator),
						name      = strings.clone(c.name, context.temp_allocator),
					})
				}
			}
		}
	}

	if changed {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	for w in wakes {
		setup_dispatch_wake(d, w.thread_id, w.name, "event", "")
	}
}

// ── MCP Process Side (`mcp_diri.odin` dispatches here) ───────────────────────

SETUP_MCP_TOOLS_JSON :: `{"name":"diri_integrations_search","description":"Search MCP/event integrations and status.","inputSchema":{"type":"object","properties":{"query":{"type":"string"}}}},` +
	`{"name":"diri_request_setup","description":"Show an inline setup card in chat; non-blocking.","inputSchema":{"type":"object","properties":{"integration":{"type":"string"},"reason":{"type":"string"},"kind":{"type":"string","enum":["mcp","event"]}},"required":["integration","reason"]}}`

@(private = "file")
setup_mcp_call :: proc(srv: ^Mcp_Server, op_json: string, allocator: mem.Allocator) -> (string, bool) {
	if srv.direct_daemon != nil {
		v, err := json.parse_string(op_json, allocator = context.temp_allocator)
		if err != .None do return strings.clone(`{"code":"invalid_argument","message":"Invalid arguments"}`, allocator), true
		o, _ := v.(json.Object)
		return strings.clone(setup_mcp_handle_op(srv.direct_daemon, json_obj_str(o, "op", ""), o), allocator), false
	}
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return strings.clone(`{"code":"diri_unreachable","message":"Diri isn't running"}`, allocator), true
	defer diri_fd_close(fd)
	if !daemon_send_line(fd, op_json) do return strings.clone(`{"code":"diri_unreachable","message":"Couldn't reach Diri"}`, allocator), true
	rx := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	tmp: [16384]u8
	for _ in 0 ..< 60 {
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) > 0 {
			k := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if k < 0 do break
			append(&rx, ..tmp[:k])
		}
		for {
			nl := -1
			for b, bi in rx do if b == '\n' {nl = bi; break}
			if nl < 0 do break
			line := string(rx[:nl])
			if strings.contains(line[:min(len(line), 40)], `"ev":"mcp_result"`) do return strings.clone(line, allocator), false
			remove_range(&rx, 0, nl + 1)
		}
	}
	return strings.clone(`{"code":"diri_unreachable","message":"Diri didn't answer"}`, allocator), true
}

@(private = "file")
setup_mcp_unwrap :: proc(reply: string, failed: bool, allocator: mem.Allocator) -> (string, bool) {
	if failed do return reply, true
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err != .None do return reply, false
	o, is_o := v.(json.Object)
	if !is_o do return reply, false
	if !json_obj_bool(o, "ok", true) {
		delete(reply, allocator)
		if eo, has := o["error"]; has {
			out, _ := json.marshal(eo, allocator = context.temp_allocator)
			return strings.clone(string(out), allocator), true
		}
		return strings.clone(`{"code":"failed","message":"Failed"}`, allocator), true
	}
	if strings.has_prefix(reply, `{"ev":"mcp_result",`) {
		out := fmt.aprintf("{{%s", reply[len(`{"ev":"mcp_result",`):], allocator = allocator)
		delete(reply, allocator)
		return out, false
	}
	return reply, false
}

@(private = "file")
setup_mcp_invoke :: proc(srv: ^Mcp_Server, op: string, args: json.Object, allocator: mem.Allocator, with_caller: bool) -> (string, bool) {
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
		// Strip secret-looking keys unread so the daemon refuses them without ever reading values.
		if setup_secret_key(k) {
			strings.write_string(&sb, "null")
			continue
		}
		out, merr := json.marshal(v, allocator = context.temp_allocator)
		if merr != nil do strings.write_string(&sb, "null")
		else do strings.write_string(&sb, string(out))
	}
	strings.write_byte(&sb, '}')
	reply, failed := setup_mcp_call(srv, strings.to_string(sb), allocator)
	return setup_mcp_unwrap(reply, failed, allocator)
}

setup_mcp_dispatch :: proc(srv: ^Mcp_Server, tool: string, args: json.Object, allocator: mem.Allocator) -> (result: string, is_error: bool, handled: bool) {
	switch tool {
	case "diri_integrations_search":
		r, e := setup_mcp_invoke(srv, "setup_search", args, allocator, false)
		return r, e, true
	case "diri_request_setup":
		r, e := setup_mcp_invoke(srv, "setup_request", args, allocator, true)
		return r, e, true
	}
	return "", false, false
}

// ── Inline Chat Setup Card UI (Anti-Slop Fluid Functionalism) ────────────────

SETUP_CARD_GAP        :: f32(10.0)
SETUP_CARD_RADIUS     :: f32(12.0)
SETUP_CARD_PAD_X      :: f32(14.0)
SETUP_CARD_PAD_Y      :: f32(12.0)
SETUP_CARD_BTN_H      :: f32(28.0)
SETUP_CARD_DONE_H     :: f32(22.0)
SETUP_CARD_ICON_SLOT  :: f32(24.0)

Setup_Card_Hit_Act :: enum u8 {
	None,
	Primary,
	Cancel,
	Dismiss,
}

Setup_Card_Hit :: struct {
	r:       Rect,
	act:     Setup_Card_Hit_Act,
	tid:     [64]u8,
	tid_len: int,
	cid:     [64]u8,
	cid_len: int,
}

@(private = "file")
g_setup_ui: struct {
	hits:  [64]Setup_Card_Hit,
	hit_n: int,
}

setup_card_frame_begin :: proc() {
	g_setup_ui.hit_n = 0
}

// Exposes recorded hits for tests and visual verification.
setup_card_hit_find :: proc(card_id: string, act: Setup_Card_Hit_Act) -> (Rect, bool) {
	for &h in g_setup_ui.hits[:g_setup_ui.hit_n] {
		if h.act == act && string(h.cid[:h.cid_len]) == card_id do return h.r, true
	}
	return {}, false
}

setup_card_hover_pointer :: proc(mx, my: f32) -> bool {
	for &h in g_setup_ui.hits[:g_setup_ui.hit_n] {
		if rect_contains(h.r, mx, my) do return true
	}
	return false
}

// Mixes attached setup cards into a message's height-cache key so state transitions re-layout immediately.
setup_cards_height_key :: proc(h_in: u64, live: ^Store_Thread, msg_idx: int) -> u64 {
	if live == nil || len(live.setup_cards) == 0 do return h_in
	h := h_in
	for &c in live.setup_cards {
		if c.after_msg != msg_idx do continue
		h = (h ~ (u64(c.state) * 31 + u64(c.needs) * 7 + (c.oauth ? 3 : 1))) * 0x100000001b3
		h = (h ~ u64(len(c.reason))) * 0x100000001b3
		h = (h ~ u64(len(c.error_msg))) * 0x100000001b3
	}
	return h | 1
}

// Brand logo (atlas) for known integrations, or .None for generic icons.
setup_integration_logo :: proc(integration_id, name: string) -> Logo_Kind {
	low := strings.to_lower(strings.trim_space(integration_id), context.temp_allocator)
	switch {
	case low == "github" || strings.has_prefix(low, "github-"): return .GitHub
	case low == "slack"  || strings.has_prefix(low, "slack-"):  return .Slack
	case low == "linear" || strings.has_prefix(low, "linear-"): return .Linear
	case low == "notion" || strings.has_prefix(low, "notion-"): return .Notion
	case low == "figma"  || strings.has_prefix(low, "figma-"):  return .Figma
	case low == "vercel" || strings.has_prefix(low, "vercel-"): return .Vercel
	case low == "sentry" || strings.has_prefix(low, "sentry-"): return .Sentry
	case low == "git"    || strings.has_prefix(low, "git-"):    return .Git
	}
	nlow := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	switch {
	case strings.contains(nlow, "github"): return .GitHub
	case strings.contains(nlow, "slack"):  return .Slack
	case strings.contains(nlow, "linear"): return .Linear
	case strings.contains(nlow, "notion"): return .Notion
	case strings.contains(nlow, "figma"):  return .Figma
	case strings.contains(nlow, "vercel"): return .Vercel
	case strings.contains(nlow, "sentry"): return .Sentry
	}
	return .None
}

@(private = "file")
setup_draw_icon :: proc(dl: ^Draw_List, c: ^Setup_Card, cx, cy, sz: f32, th: ^Theme, muted: bool) {
	if lid := setup_integration_logo(c.integration_id, c.name); lid != .None {
		draw_agent_logo(dl, lid, cx, cy, sz, muted ? th.text_muted : agent_logo_tint(lid, th))
		return
	}
	if c.kind == "event" {
		if k, ok := event_source_kind_from_str(c.integration_id); ok {
			events_draw_kind_icon(dl, k, cx, cy, sz, th, muted)
			return
		}
	}
	draw_mcp_icon(dl, cx, cy, muted ? th.text_muted : th.text_secondary)
}

setup_card_primary_label :: proc(c: ^Setup_Card) -> string {
	if c.state == .Failed do return "Try again"
	switch c.needs {
	case .Install: return c.oauth ? "Install and connect" : "Install"
	case .Connect: return "Connect"
	case .Enable:  return "Turn on"
	}
	return "Connect"
}

@(private = "file")
Setup_Card_Layout :: struct {
	h:          f32,
	stacked:    bool,
	title_pt:   f32,
	body_pt:    f32,
	body_lh:    f32,
	text_x:     f32,
	text_w:     f32,
	reason_h:   f32,
	err_h:      f32,
	action_r:   Rect, // relative to card top-left (Primary button or Connecting…+Cancel area)
	cancel_r:   Rect, // relative to card top-left (when .Connecting)
	dismiss_r:  Rect, // relative to card top-left (when .Pending / .Failed)
	btn_label:  string,
}

@(private = "file")
setup_card_layout :: proc(c: ^Setup_Card, w: f32) -> (l: Setup_Card_Layout) {
	if c == nil || c.state == .Dismissed do return {}
	if c.state == .Connected {
		l.h = SETUP_CARD_DONE_H
		return l
	}

	l.title_pt = 13.5
	l.body_pt = 12.5
	l.body_lh = 17.5
	l.text_x = SETUP_CARD_PAD_X + SETUP_CARD_ICON_SLOT

	// Measure right-side action width.
	right_w: f32 = 0
	if c.state == .Connecting {
		conn_w := measure_text("Connecting…", 12.5, .Regular)
		canc_w := measure_text("Cancel", 12.5, .Regular) + 14.0
		right_w = conn_w + 10.0 + canc_w
	} else {
		l.btn_label = setup_card_primary_label(c)
		bw := measure_text(l.btn_label, 12.5, .Regular) + 26.0
		right_w = bw + 26.0 // primary button + quiet dismiss ×
	}

	// Stack button below text only on very narrow panes.
	inline_text_w := w - l.text_x - SETUP_CARD_PAD_X - right_w - 14.0
	l.stacked = inline_text_w < 170.0
	l.text_w = l.stacked ? max(80.0, w - l.text_x - SETUP_CARD_PAD_X - 24.0) : inline_text_w

	sub_text := c.reason
	if c.state == .Connecting && len(sub_text) == 0 do sub_text = "Finish sign-in in your browser."
	if len(sub_text) > 0 {
		n_lines, _ := measure_text_wrapped(sub_text, l.text_w, l.body_pt, l.body_lh, .Regular)
		l.reason_h = f32(clamp(n_lines, 1, 3)) * l.body_lh
	}
	if c.state == .Failed && len(c.error_msg) > 0 {
		l.err_h = 16.5
	}

	title_h := f32(19.0)
	text_block_h := title_h
	if l.reason_h > 0 do text_block_h += 3.0 + l.reason_h
	if l.err_h > 0 do text_block_h += 4.0 + l.err_h

	if l.stacked {
		action_y := SETUP_CARD_PAD_Y + text_block_h + 10.0
		l.h = action_y + SETUP_CARD_BTN_H + SETUP_CARD_PAD_Y
		if c.state == .Connecting {
			canc_w := measure_text("Cancel", 12.5, .Regular) + 14.0
			l.cancel_r = Rect{w - SETUP_CARD_PAD_X - canc_w, action_y + 2.0, canc_w, 24.0}
			l.action_r = Rect{l.text_x, action_y, max(40.0, l.cancel_r.x - l.text_x - 8.0), SETUP_CARD_BTN_H}
		} else {
			bw := measure_text(l.btn_label, 12.5, .Regular) + 26.0
			l.action_r = Rect{l.text_x, action_y, min(bw, w - l.text_x - SETUP_CARD_PAD_X), SETUP_CARD_BTN_H}
			l.dismiss_r = Rect{w - SETUP_CARD_PAD_X - 22.0, SETUP_CARD_PAD_Y - 1.0, 22.0, 22.0}
		}
	} else {
		body_h := max(text_block_h, SETUP_CARD_BTN_H)
		l.h = SETUP_CARD_PAD_Y * 2.0 + body_h
		cy := l.h * 0.5
		if c.state == .Connecting {
			canc_w := measure_text("Cancel", 12.5, .Regular) + 14.0
			l.cancel_r = Rect{w - SETUP_CARD_PAD_X - canc_w, cy - 12.0, canc_w, 24.0}
			conn_w := measure_text("Connecting…", 12.5, .Regular)
			l.action_r = Rect{l.cancel_r.x - 10.0 - conn_w, cy - 12.0, conn_w, 24.0}
		} else {
			l.dismiss_r = Rect{w - SETUP_CARD_PAD_X - 22.0, cy - 11.0, 22.0, 22.0}
			bw := measure_text(l.btn_label, 12.5, .Regular) + 26.0
			l.action_r = Rect{l.dismiss_r.x - 6.0 - bw, cy - SETUP_CARD_BTN_H * 0.5, bw, SETUP_CARD_BTN_H}
		}
	}
	return l
}

setup_card_single_height :: proc(c: ^Setup_Card, w: f32) -> f32 {
	l := setup_card_layout(c, w)
	if l.h <= 0 do return 0
	return l.h + SETUP_CARD_GAP
}

@(private = "file")
setup_card_matches_slot :: proc(c: ^Setup_Card, msg_idx, msg_count: int) -> bool {
	if c.state == .Dismissed do return false
	if msg_idx >= 0 {
		return c.after_msg == msg_idx
	}
	// Trailing slot: cards with after_msg < 0 or after_msg >= msg_count.
	return c.after_msg < 0 || c.after_msg >= msg_count
}

setup_cards_height_after_msg :: proc(live: ^Store_Thread, msg_idx: int, w: f32) -> f32 {
	if live == nil || len(live.setup_cards) == 0 do return 0
	total: f32 = 0
	for &c in live.setup_cards {
		if !setup_card_matches_slot(&c, msg_idx, len(live.messages)) do continue
		total += setup_card_single_height(&c, w)
	}
	return total
}

setup_cards_height_trailing :: proc(live: ^Store_Thread, w: f32) -> f32 {
	return setup_cards_height_after_msg(live, -1, w)
}

@(private = "file")
setup_record_hit :: proc(r, vp: Rect, act: Setup_Card_Hit_Act, tid, cid: string) {
	hr := rect_intersect(r, vp)
	if hr.w <= 0 || hr.h <= 0 || g_setup_ui.hit_n >= len(g_setup_ui.hits) do return
	h := &g_setup_ui.hits[g_setup_ui.hit_n]
	h.r = hr
	h.act = act
	h.tid_len = copy(h.tid[:], tid)
	h.cid_len = copy(h.cid[:], cid)
	g_setup_ui.hit_n += 1
}

// Draws a single inline setup card at (x, y, w). Returns total vertical height consumed (including gap).
setup_card_draw_one :: proc(
	dl: ^Draw_List,
	c: ^Setup_Card,
	tid: string,
	x, y, w: f32,
	vp: Rect,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> f32 {
	l := setup_card_layout(c, w)
	if l.h <= 0 do return 0
	if y > vp.y + vp.h || y + l.h < vp.y do return l.h + SETUP_CARD_GAP

	// Completed state: collapses into a quiet one-line confirmation (matches ask_answered_rows, no box, no pulsing dot).
	if c.state == .Connected {
		row := Rect{x, y, w, SETUP_CARD_DONE_H}
		draw_ui_icon(dl, .Check, x + 5.5, y + SETUP_CARD_DONE_H * 0.5, 11.5, th.text_muted)
		txt := fmt.tprintf("Connected · %s", c.name)
		draw_text_ellipsized(dl, txt, x + 17.5, row, max(20.0, w - 17.5), 12.5, th.text_muted, .Regular)
		return l.h + SETUP_CARD_GAP
	}

	// Active / Connecting / Failed card: single flat elevated surface with 1px hairline border (no card-inside-card).
	card_r := Rect{x, y, w, l.h}
	bg := surface_color(th, th.dark ? 2 : 3)
	draw_rect(dl, card_r, bg, SETUP_CARD_RADIUS, th.border, 1.0)

	// Left icon optically aligned with the integration title baseline.
	icon_cx := x + SETUP_CARD_PAD_X + 8.0
	icon_cy := y + SETUP_CARD_PAD_Y + 9.5
	setup_draw_icon(dl, c, icon_cx, icon_cy, 15.0, th, c.state == .Connecting)

	// Integration title (plain sentence-case name, no eyebrow, no pill).
	tx := x + l.text_x
	ty := y + SETUP_CARD_PAD_Y
	draw_text_ellipsized(dl, c.name, tx, Rect{tx, ty, l.text_w, 19.0}, l.text_w, l.title_pt, th.text, .Medium)
	ty += 19.0

	// Agent's 1-sentence plain reason.
	sub_text := c.reason
	if c.state == .Connecting && len(sub_text) == 0 do sub_text = "Finish sign-in in your browser."
	if l.reason_h > 0 && len(sub_text) > 0 {
		ty += 3.0
		rold := clip_push(dl, Rect{tx, ty, l.text_w, l.reason_h})
		sub_col := c.state == .Connecting ? th.text_muted : th.text_secondary
		_ = draw_text_wrapped(dl, sub_text, tx, ty, l.text_w, l.body_pt, l.body_lh, sub_col, .Regular)
		dl.clip = rold
		ty += l.reason_h
	}

	// Exceptional failure line only when state == .Failed.
	if l.err_h > 0 && len(c.error_msg) > 0 {
		ty += 4.0
		err_col := th.dark ? Color{0.86, 0.45, 0.46, 1} : Color{0.72, 0.25, 0.29, 1}
		draw_text_ellipsized(dl, c.error_msg, tx, Rect{tx, ty, l.text_w, l.err_h}, l.text_w, 12.0, err_col, .Regular)
	}

	// Right-side controls.
	in_vp := !blocked && rect_contains(vp, mx, my)
	if c.state == .Connecting {
		ar := Rect{x + l.action_r.x, y + l.action_r.y, l.action_r.w, l.action_r.h}
		draw_text_centered_y(dl, "Connecting…", ar.x, ar, 12.5, th.text_muted, .Regular)

		cr := Rect{x + l.cancel_r.x, y + l.cancel_r.y, l.cancel_r.w, l.cancel_r.h}
		c_hov := in_vp && rect_contains(cr, mx, my)
		if c_hov do draw_rect(dl, cr, th.hover_fill, 7.0)
		draw_text_center(dl, "Cancel", cr, 12.5, c_hov ? th.text : th.text_secondary, .Regular)
		setup_record_hit(cr, vp, .Cancel, tid, c.id)
	} else {
		br := Rect{x + l.action_r.x, y + l.action_r.y, l.action_r.w, l.action_r.h}
		b_hov := in_vp && rect_contains(br, mx, my)
		draw_ff_button(dl, br, l.btn_label, .Primary, th, .Compact, b_hov, false, false)
		setup_record_hit(br, vp, .Primary, tid, c.id)

		dr := Rect{x + l.dismiss_r.x, y + l.dismiss_r.y, l.dismiss_r.w, l.dismiss_r.h}
		d_hov := in_vp && rect_contains(dr, mx, my)
		if d_hov do draw_rect(dl, dr, th.hover_fill, 11.0)
		draw_ui_icon(dl, .X_Close, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 11.0, d_hov ? th.text : th.text_muted)
		setup_record_hit(dr, vp, .Dismiss, tid, c.id)
	}

	return l.h + SETUP_CARD_GAP
}

setup_cards_draw_after_msg :: proc(
	dl: ^Draw_List,
	live: ^Store_Thread,
	msg_idx: int,
	x, y, w: f32,
	vp: Rect,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> f32 {
	if live == nil || len(live.setup_cards) == 0 do return 0
	cy := y
	for &c in live.setup_cards {
		if !setup_card_matches_slot(&c, msg_idx, len(live.messages)) do continue
		cy += setup_card_draw_one(dl, &c, live.id, x, cy, w, vp, th, mx, my, blocked)
	}
	return cy - y
}

setup_cards_draw_trailing :: proc(
	dl: ^Draw_List,
	live: ^Store_Thread,
	x, y, w: f32,
	vp: Rect,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> f32 {
	return setup_cards_draw_after_msg(dl, live, -1, x, y, w, vp, th, mx, my, blocked)
}

// ── Client-Side Click Handling & Daemon Ops ──────────────────────────────────

daemon_client_setup_card_action :: proc(c: ^Daemon_Client, thread_id, card_id, action: string) -> bool {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"setup_card_action","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"card_id":`)
	json_write_str(&sb, card_id)
	strings.write_string(&sb, `,"action":`)
	json_write_str(&sb, action)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

@(private = "file")
setup_card_needs_settings_form :: proc(app: ^App_State, c: ^Setup_Card) -> (open_mcp_form: bool, preset_key: string, open_events: bool, ev_kind: Event_Source_Kind, ev_fix_idx: int) {
	ev_fix_idx = -1
	if c.kind == "event" {
		if c.needs == .Enable do return // daemon turns it on in 1 click without opening Settings
		if len(c.source_name) > 0 {
			for &es, i in app.client.events.sources {
				if es.name == c.source_name {
					return false, "", true, es.kind, i
				}
			}
		}
		if k, ok := event_source_kind_from_str(c.integration_id); ok {
			for &es, i in app.client.events.sources {
				if es.kind == k do return false, "", true, k, i
			}
			return false, "", true, k, -1
		}
		return false, "", true, .Webhook, -1
	}
	// MCP: header-auth presets (e.g. GitHub PAT) or existing header-auth servers without keys open Settings › MCP.
	if c.needs == .Install {
		if p, has := mcpx_preset(c.integration_id); has && p.auth == .Headers {
			return true, p.key, false, .Webhook, -1
		}
	}
	if c.needs == .Connect {
		for &srv in g_mcpx_ui.servers {
			if (len(c.server_id) > 0 && srv.id == c.server_id) || strings.equal_fold(srv.preset, c.integration_id) || strings.equal_fold(srv.name, c.name) {
				if srv.auth == "headers" {
					return true, srv.preset, false, .Webhook, -1
				}
				break
			}
		}
	}
	return
}

// Handles mouse press on an inline setup card. Returns true if consumed.
setup_card_mouse_down :: proc(app: ^App_State, x, y: f32, dlg_r, from: Rect) -> bool {
	if app.beh.overlay_count > 0 do return false
	for i in 0 ..< g_setup_ui.hit_n {
		h := &g_setup_ui.hits[i]
		if !rect_contains(h.r, x, y) do continue
		tid := string(h.tid[:h.tid_len])
		cid := string(h.cid[:h.cid_len])
		ti := store_find_thread(&app.client.state, tid)
		if ti < 0 do return false
		live := &app.client.state.threads[ti]
		c := setup_card_find(live, cid)
		if c == nil do return true

		switch h.act {
		case .None:
			return true
		case .Dismiss:
			c.state = .Dismissed
			if daemon_client_connected(&app.client) do _ = daemon_client_setup_card_action(&app.client, tid, cid, "dismiss")
			return true
		case .Cancel:
			c.state = .Pending
			replace_str(&c.error_msg, "")
			if daemon_client_connected(&app.client) do _ = daemon_client_setup_card_action(&app.client, tid, cid, "cancel")
			return true
		case .Primary:
			open_mcp, preset_key, open_ev, ev_kind, ev_fix := setup_card_needs_settings_form(app, c)
			if open_mcp {
				c.state = .Connecting
				if daemon_client_connected(&app.client) do _ = daemon_client_setup_card_action(&app.client, tid, cid, "connecting")
				settings_open_tab(app, .Mcp, dlg_r, from)
				if len(preset_key) > 0 do mcpx_settings_open_form(preset_key)
				mcpx_client_get(&app.client, mcpx_active_cwd(app))
				return true
			}
			if open_ev {
				c.state = .Connecting
				if daemon_client_connected(&app.client) do _ = daemon_client_setup_card_action(&app.client, tid, cid, "connecting")
				settings_open_tab(app, .Events, dlg_r, from) // Settings › Events
				if ev_fix >= 0 && ev_fix < len(app.client.events.sources) {
					events_flow_open_fix(&app.events_view.flow, ev_fix, &app.client.events)
				} else {
					events_flow_open(&app.events_view.flow, ev_kind, &app.client)
				}
				return true
			}
			// OAuth MCP install/connect or 1-click Turn on: execute right in-place without leaving chat!
			c.state = .Connecting
			replace_str(&c.error_msg, "")
			if daemon_client_connected(&app.client) do _ = daemon_client_setup_card_action(&app.client, tid, cid, "run")
			return true
		}
	}
	return false
}
