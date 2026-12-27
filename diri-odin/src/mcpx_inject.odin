package diri

// What an agent gets at launch so it sees Diri's shared MCP servers (docs/mcp-proxy.md), in its
// own format, next to the Diri tools (mcp_inject_env_and_args, mcp_diri.odin). Nothing is written
// to the agent's own settings; ~/.codex/config.toml is only read, for "only Diri's servers".
//
//   Claude Code  entries in the --mcp-config file (0600): type http, URL, bearer header;
//                --strict-mcp-config when only Diri's servers are wanted
//   Codex        -c mcp_servers.<slug>.url=… and bearer_token_env_var (the token stays out of
//                argv, which other users can read); enabled=false for its own servers when asked
//   OpenCode     remote entries in OPENCODE_CONFIG_CONTENT (an environment variable)
//   ACP agents   stdio entries in session/new|load mcpServers (Gemini/agy chats, acp_driver.odin)
//   others       stdio entries running `diri-odin --mcp-proxy <slug>` in the file they read
//
// The token names the agent's session (mcpx_session_token). An agent whose daemon serves no
// gateway, or has no server on, gets nothing extra.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

MCPX_TOKEN_ENV         :: "DIRI_MCP_TOKEN"
MCPX_URL_ENV           :: "DIRI_MCP_URL"
MCPX_AUTH_ENV          :: "DIRI_MCP_AUTH"
MCPX_TOOL_EXPOSURE_ENV :: "DIRI_MCP_TOOL_EXPOSURE"

Mcpx_Plan_Server :: struct {
	slug: string,
	name: string,
}

Mcpx_Plan :: struct {
	port:         int,
	token:        string,
	servers:      []Mcpx_Plan_Server, // the ones agents see (compact: one, "diri-tools")
	compact:      bool,
	auto_compact: bool, // true when > MCPX_TOOL_EXPOSURE_THRESHOLD triggered compact mode automatically
	total_tools:  int,  // known enabled tools across shared servers
	only_diri:    bool,
}

// Tests skip the "is it listening" check.
g_mcpx_inject_no_probe: bool

// What to add for `session_id` (temp), ok=false when there is nothing to add.
mcpx_inject_plan :: proc(session_id: string, dir := "") -> (plan: Mcpx_Plan, ok: bool) {
	d := len(dir) > 0 ? dir : diri_data_dir(context.temp_allocator)
	cfg: Mcpx_Config
	if !mcpx_config_load(d, &cfg, context.temp_allocator) do return {}, false
	on := make([dynamic]Mcpx_Plan_Server, 0, len(cfg.servers), context.temp_allocator)
	total_tools := 0
	in_daemon := g_mcpx.loaded && g_mcpx.dir == d
	for &s in cfg.servers {
		if !s.enabled || s.plugin_off do continue
		append(&on, Mcpx_Plan_Server{s.slug, s.name})
		tc := s.cached_tools
		if in_daemon {
			if up := mcpx_up_find(s.id); up != nil {
				_, _, live_tc := mcpx_up_status(up)
				if live_tc > 0 do tc = live_tc
			}
		}
		if tc > 0 do total_tools += tc
	}
	if len(on) == 0 do return {}, false
	port := mcpx_gateway_port(d)
	if port == 0 do return {}, false
	if !g_mcpx_inject_no_probe {
		fd := diri_phone_connect_local(i32(port))
		if fd < 0 do return {}, false
		diri_fd_close(fd)
	}
	key: [32]u8
	if !mcpx_key_load(d, &key, false) do return {}, false
	eff_compact, auto_gated := mcpx_exposure_effective(&cfg, total_tools)
	plan = Mcpx_Plan{
		port         = port,
		token        = mcpx_session_token(&key, session_id),
		compact      = eff_compact,
		auto_compact = auto_gated,
		total_tools  = total_tools,
		only_diri    = cfg.only_diri,
	}
	if eff_compact {
		one := make([]Mcpx_Plan_Server, 1, context.temp_allocator)
		one[0] = {slug = "diri-tools", name = "Diri"}
		plan.servers = one
	} else {
		plan.servers = on[:]
	}
	return plan, true
}

mcpx_plan_url :: proc(p: ^Mcpx_Plan, slug: string) -> string {
	if p.compact do return fmt.tprintf("http://127.0.0.1:%d/mcp", p.port)
	return fmt.tprintf("http://127.0.0.1:%d/mcp/%s", p.port, slug)
}

// `,"slug":{…}` entries for an `mcpServers` object (Claude's format). `stdio_exe` != "": each
// entry runs the stdio bridge instead (agents that may not speak HTTP).
mcpx_claude_entries :: proc(p: ^Mcpx_Plan, stdio_exe := "", allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_byte(&sb, ',')
		json_write_str(&sb, s.slug)
		if len(stdio_exe) > 0 {
			strings.write_string(&sb, `:{"type":"stdio","command":`)
			json_write_str(&sb, stdio_exe)
			strings.write_string(&sb, `,"args":["--mcp-proxy",`)
			json_write_str(&sb, p.compact ? "" : s.slug)
			strings.write_string(&sb, `],"env":{"` + MCPX_TOKEN_ENV + `":`)
			json_write_str(&sb, p.token)
			strings.write_string(&sb, "}}")
		} else {
			strings.write_string(&sb, `:{"type":"http","url":`)
			json_write_str(&sb, mcpx_plan_url(p, s.slug))
			strings.write_string(&sb, `,"headers":{"Authorization":`)
			json_write_str(&sb, strings.concatenate({"Bearer ", p.token}, context.temp_allocator))
			strings.write_string(&sb, "}}")
		}
	}
	return strings.to_string(sb)
}

// `,{…}` entries for an ACP session/new|load `mcpServers` array (Gemini/agy and other ACP agents):
// stdio bridges, since ACP only promises stdio, with the token in their environment.
mcpx_acp_entries :: proc(p: ^Mcpx_Plan, exe: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_string(&sb, `,{"name":`)
		json_write_str(&sb, s.slug)
		strings.write_string(&sb, `,"command":`)
		json_write_str(&sb, exe)
		strings.write_string(&sb, `,"args":["--mcp-proxy",`)
		json_write_str(&sb, p.compact ? "" : s.slug)
		strings.write_string(&sb, `],"env":[{"name":"` + MCPX_TOKEN_ENV + `","value":`)
		json_write_str(&sb, p.token)
		strings.write_string(&sb, "}]}")
	}
	return strings.to_string(sb)
}

// `,{…}` Streamable HTTP entries for ACP agents that explicitly advertise `mcpCapabilities.http: true`.
mcpx_acp_http_entries :: proc(p: ^Mcpx_Plan, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_string(&sb, `,{"type":"http","name":`)
		json_write_str(&sb, s.slug)
		strings.write_string(&sb, `,"url":`)
		json_write_str(&sb, mcpx_plan_url(p, s.slug))
		strings.write_string(&sb, `,"headers":[{"name":"Authorization","value":`)
		json_write_str(&sb, strings.concatenate({"Bearer ", p.token}, context.temp_allocator))
		strings.write_string(&sb, "}]}")
	}
	return strings.to_string(sb)
}

// Picks native ACP HTTP entries only when the agent advertised `mcpCapabilities.http: true`,
// otherwise bridges every shared HTTP/SSE server through Diri's `--mcp-proxy` stdio proxy.
mcpx_acp_entries_for_caps :: proc(p: ^Mcpx_Plan, exe: string, supports_http: bool, allocator := context.temp_allocator) -> string {
	if supports_http do return mcpx_acp_http_entries(p, allocator)
	if len(exe) == 0 do return ""
	return mcpx_acp_entries(p, exe, allocator)
}

// Builds a single stdio-bridged ACP `mcpServers` entry for an arbitrary HTTP/SSE MCP endpoint
// (`DIRI_MCP_URL`), used when routing HTTP MCP servers to stdio-only ACP agents.
mcpx_acp_http_bridge_entry :: proc(name, url, token, exe: string, allocator := context.temp_allocator) -> string {
	if len(name) == 0 || len(url) == 0 || len(exe) == 0 do return ""
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"name":`)
	json_write_str(&sb, name)
	strings.write_string(&sb, `,"command":`)
	json_write_str(&sb, exe)
	strings.write_string(&sb, `,"args":["--mcp-proxy",""],"env":[{"name":"` + MCPX_URL_ENV + `","value":`)
	json_write_str(&sb, url)
	strings.write_byte(&sb, '}')
	if len(token) > 0 {
		strings.write_string(&sb, `,{"name":"` + MCPX_TOKEN_ENV + `","value":`)
		json_write_str(&sb, token)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// OpenCode's `mcp` entries.
mcpx_opencode_entries :: proc(p: ^Mcpx_Plan, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for s in p.servers {
		strings.write_byte(&sb, ',')
		json_write_str(&sb, s.slug)
		strings.write_string(&sb, `:{"type":"remote","enabled":true,"url":`)
		json_write_str(&sb, mcpx_plan_url(p, s.slug))
		strings.write_string(&sb, `,"headers":{"Authorization":`)
		json_write_str(&sb, strings.concatenate({"Bearer ", p.token}, context.temp_allocator))
		strings.write_string(&sb, "}}")
	}
	return strings.to_string(sb)
}

// Puts `entries` (",…" pairs) into the server map of a config the builders in mcp_diri.odin make:
// `{"mcpServers":{…}}` / `{"mcp":{…}}`, so the map is closed by the last two braces.
mcpx_splice :: proc(cfg_json, entries: string, allocator := context.temp_allocator) -> string {
	if len(entries) == 0 || !strings.has_suffix(cfg_json, "}}") do return strings.clone(cfg_json, allocator)
	return strings.concatenate({cfg_json[:len(cfg_json) - 2], entries, "}}"}, allocator)
}

// Codex: `-c` overrides. The token goes in the environment (MCPX_TOKEN_ENV), not argv.
// A `-c` table merges into Codex's own table of the same name, and Codex refuses to start when
// that leaves a url next to a stdio server's command ("url is not supported for stdio"). Servers
// Diri imported from config.toml keep their name, so such a server goes in under "diri-<slug>"
// and Codex's own copy is turned off for this run: Diri's connection replaces it, as it does for
// a url server of the same name.
mcpx_codex_args :: proc(p: ^Mcpx_Plan, out: ^[dynamic]string, allocator := context.allocator) {
	home := os.get_env("CODEX_HOME", context.temp_allocator)
	if len(home) == 0 do home = fmt.tprintf("%s/.codex", os.get_env("HOME", context.temp_allocator))
	own: [dynamic]Mcpx_Import
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/config.toml", home), context.temp_allocator); err == nil {
		own = mcpx_codex_servers(string(data))
	}
	defer mcpx_imports_destroy(&own)
	own_conflicts :: proc(own: []Mcpx_Import, name: string) -> bool {
		for m in own do if m.name == name && (len(m.command) > 0 || len(m.headers) > 0 || len(m.env) > 0) do return true
		return false
	}
	off := make([dynamic]string, context.temp_allocator)
	for s in p.servers {
		key := s.slug
		if own_conflicts(own[:], s.slug) {
			key = fmt.tprintf("diri-%s", s.slug)
			append(&off, s.slug)
		}
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.url=%s", key, mcp_toml_quote(mcpx_plan_url(p, s.slug)), allocator = allocator))
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.bearer_token_env_var=\"%s\"", key, MCPX_TOKEN_ENV, allocator = allocator))
	}
	if p.only_diri {
		// Its own servers, turned off for this run only.
		for m in own {
			if m.name == MCP_SERVER_NAME || !mcpx_toml_bare_key(m.name) do continue
			ours := false
			for s in p.servers do if s.slug == m.name do ours = true
			if ours do continue
			append(&off, m.name)
		}
	}
	for name in off {
		append(out, strings.clone("-c", allocator))
		append(out, fmt.aprintf("mcp_servers.%s.enabled=false", name, allocator = allocator))
	}
}

// A name Codex's -c accepts unquoted in a dotted key.
mcpx_toml_bare_key :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}

// The token for an agent the daemon spawns itself (its environment is the daemon's): through
// /usr/bin/env, as accounts_apply_argv does, so it never sits in argv as a flag value.
mcpx_argv_env :: proc(argv: ^[dynamic]cstring, env: []Mcp_Env_Pair) {
	for e in env do if e.key == MCPX_TOKEN_ENV {
		kv := strings.clone_to_cstring(fmt.tprintf("%s=%s", e.key, e.value), context.temp_allocator)
		if len(argv) > 0 && string(argv[0]) == "/usr/bin/env" do inject_at(argv, 1, kv)
		else do inject_at(argv, 0, cstring("/usr/bin/env"), kv)
		return
	}
}

// ── `diri-odin --mcp-proxy <slug>`: the HTTP-over-stdio ACP bridge ───────────
// For ACP and stdio-only agents that don't speak Streamable HTTP MCP directly: each JSON-RPC line
// from stdin is POSTed to Diri's gateway (or `DIRI_MCP_URL`), tracking `Mcp-Session-Id` and
// `MCP-Protocol-Version`, unpacking both JSON and `text/event-stream` SSE replies, and cleanly
// issuing `DELETE` on disconnect (matching T3 Code's AcpMcpStdioBridge / mcpOverAcpBridge).

Mcpx_Bridge_Send_Fn :: proc(
	user: rawptr,
	method, url: string,
	headers: []string,
	body: string,
	timeout_s: int,
	on_sse: Mcpx_Sse_Fn,
	sse_user: rawptr,
) -> Mcpx_Http_Resp

Mcpx_Bridge :: struct {
	slug:             string, // heap: gateway server slug, "" for compact /mcp, "_diri" for built-in
	endpoint:         string, // heap: resolved HTTP URL
	endpoint_fixed:   bool,   // true when set explicitly via DIRI_MCP_URL
	data_dir:         string, // heap: optional override for mcp-gateway.json discovery (tests)
	token:            string, // heap: Bearer token (DIRI_MCP_TOKEN)
	auth_header:      string, // heap: raw Authorization header override (DIRI_MCP_AUTH)
	tool_exposure:    string, // heap: optional X-Diri-Tool-Exposure value
	session_id:       string, // heap: Mcp-Session-Id negotiated with endpoint
	protocol_version: string, // heap: MCP-Protocol-Version from initialize result
	generation:       u64,    // bumped on each initialize so stale replies can't restore old session
	send_fn:          Mcpx_Bridge_Send_Fn,
	send_user:        rawptr,
}

mcpx_bridge_destroy :: proc(b: ^Mcpx_Bridge) {
	delete(b.slug)
	delete(b.endpoint)
	delete(b.data_dir)
	delete(b.token)
	delete(b.auth_header)
	delete(b.tool_exposure)
	delete(b.session_id)
	delete(b.protocol_version)
	b^ = {}
}

@(private = "file")
bridge_send :: proc(b: ^Mcpx_Bridge, method, url: string, headers: []string, body: string, timeout_s: int, on_sse: Mcpx_Sse_Fn = nil, sse_user: rawptr = nil) -> Mcpx_Http_Resp {
	if b.send_fn != nil {
		return b.send_fn(b.send_user, method, url, headers, body, timeout_s, on_sse, sse_user)
	}
	return mcpx_http(method, url, headers, body, timeout_s, on_sse, sse_user)
}

@(private = "file")
bridge_resolve_endpoint :: proc(b: ^Mcpx_Bridge) -> bool {
	if len(b.endpoint) > 0 do return true
	if b.endpoint_fixed do return false
	dir := len(b.data_dir) > 0 ? b.data_dir : diri_data_dir(context.temp_allocator)
	port := mcpx_gateway_port(dir)
	if port <= 0 do return false
	b.endpoint = len(b.slug) > 0 ? fmt.aprintf("http://127.0.0.1:%d/mcp/%s", port, b.slug) : fmt.aprintf("http://127.0.0.1:%d/mcp", port)
	return true
}

@(private = "file")
bridge_header_safe :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 256 do return false
	if strings.trim_space(s) != s do return false
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] > 0x7E do return false
	}
	return true
}

@(private = "file")
bridge_protocol_version_of :: proc(payload: string) -> string {
	v, perr := json.parse(transmute([]u8)payload, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return ""
	o, ok := v.(json.Object)
	if !ok do return ""
	res, okr := o["result"].(json.Object)
	if !okr do return ""
	return json_obj_str(res, "protocolVersion")
}

@(private = "file")
bridge_error_json :: proc(id_raw: string, code: int, msg: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, len(id_raw) > 0 ? id_raw : "null", code)
	json_write_str(&sb, msg)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
Bridge_Sse_Collector :: struct {
	items: [dynamic]string, // heap strings, freed by caller
}

@(private = "file")
bridge_sse_cb :: proc(user: rawptr, ev: Mcpx_Sse_Event) -> bool {
	col := (^Bridge_Sse_Collector)(user)
	t := strings.trim_space(ev.data)
	if len(t) > 0 && (t[0] == '{' || t[0] == '[') {
		append(&col.items, strings.clone(t))
	}
	return true
}

// Sends a best-effort HTTP DELETE to terminate an open Streamable HTTP MCP session on shutdown.
mcpx_bridge_close :: proc(b: ^Mcpx_Bridge) {
	if len(b.session_id) == 0 || len(b.endpoint) == 0 do return
	hdrs := make([dynamic]string, 0, 4, context.temp_allocator)
	if len(b.auth_header) > 0 {
		append(&hdrs, strings.concatenate({"Authorization: ", b.auth_header}, context.temp_allocator))
	} else if len(b.token) > 0 {
		append(&hdrs, strings.concatenate({"Authorization: Bearer ", b.token}, context.temp_allocator))
	}
	append(&hdrs, strings.concatenate({"Mcp-Session-Id: ", b.session_id}, context.temp_allocator))
	if len(b.protocol_version) > 0 {
		append(&hdrs, strings.concatenate({"MCP-Protocol-Version: ", b.protocol_version}, context.temp_allocator))
	}
	r := bridge_send(b, "DELETE", b.endpoint, hdrs[:], "", 5)
	mcpx_http_resp_destroy(&r)
	delete(b.session_id)
	b.session_id = ""
}

// Processes one newline-delimited JSON-RPC message through the HTTP MCP bridge and appends
// zero or more JSON-RPC reply lines to `replies` (allocated with `allocator`).
mcpx_bridge_step :: proc(b: ^Mcpx_Bridge, raw_line: string, replies: ^[dynamic]string, allocator := context.temp_allocator) {
	line := strings.trim_space(raw_line)
	if len(line) == 0 do return
	if len(line) > MCPX_BODY_LIMIT {
		append(replies, bridge_error_json(bridge_id(line), -32600, "MCP bridge message exceeds 8 MiB.", allocator))
		return
	}
	v, perr := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None {
		append(replies, bridge_error_json("null", -32700, "Parse error", allocator))
		return
	}
	obj, is_obj := v.(json.Object)
	if !is_obj {
		append(replies, bridge_error_json("null", -32600, "Invalid Request", allocator))
		return
	}

	method := json_obj_str(obj, "method")
	id_raw := mcpx_raw(obj, "id")
	has_id := len(id_raw) > 0 && id_raw != "null"

	// Re-initializing starts a fresh MCP session; MCP rejects initialize carrying an old Mcp-Session-Id.
	if method == "initialize" {
		b.generation += 1
		delete(b.session_id); b.session_id = ""
		delete(b.protocol_version); b.protocol_version = ""
	}
	req_gen := b.generation

	if !bridge_resolve_endpoint(b) {
		if has_id {
			msg := b.endpoint_fixed ? "MCP endpoint is not configured." : "Diri isn't running."
			append(replies, bridge_error_json(id_raw, -32000, msg, allocator))
		}
		return
	}

	build_headers :: proc(b: ^Mcpx_Bridge, method: string, obj: json.Object) -> []string {
		h := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&h, "Content-Type: application/json", "Accept: application/json, text/event-stream")
		if len(b.auth_header) > 0 {
			append(&h, strings.concatenate({"Authorization: ", b.auth_header}, context.temp_allocator))
		} else if len(b.token) > 0 {
			append(&h, strings.concatenate({"Authorization: Bearer ", b.token}, context.temp_allocator))
		}
		if len(b.tool_exposure) > 0 && bridge_header_safe(b.tool_exposure) {
			append(&h, strings.concatenate({"X-Diri-Tool-Exposure: ", b.tool_exposure}, context.temp_allocator))
		}
		if len(b.session_id) > 0 {
			append(&h, strings.concatenate({"Mcp-Session-Id: ", b.session_id}, context.temp_allocator))
		}
		if len(b.protocol_version) > 0 {
			append(&h, strings.concatenate({"MCP-Protocol-Version: ", b.protocol_version}, context.temp_allocator))
		}
		if len(method) > 0 && bridge_header_safe(method) {
			append(&h, strings.concatenate({"Mcp-Method: ", method}, context.temp_allocator))
			if po, okp := obj["params"].(json.Object); okp {
				target := ""
				switch method {
				case "tools/call", "prompts/get": target = json_obj_str(po, "name")
				case "resources/read":            target = json_obj_str(po, "uri")
				}
				if bridge_header_safe(target) {
					append(&h, strings.concatenate({"Mcp-Name: ", target}, context.temp_allocator))
				}
			}
		}
		return h[:]
	}

	col: Bridge_Sse_Collector
	defer {
		for s in col.items do delete(s)
		delete(col.items)
	}
	hdrs := build_headers(b, method, obj)
	r := bridge_send(b, "POST", b.endpoint, hdrs, line, 3600, bridge_sse_cb, &col)
	if r.status < 0 && !b.endpoint_fixed {
		// Gateway may have restarted on a new port: re-read port and retry once.
		mcpx_http_resp_destroy(&r)
		for s in col.items do delete(s)
		clear(&col.items)
		delete(b.endpoint)
		b.endpoint = ""
		if bridge_resolve_endpoint(b) {
			r = bridge_send(b, "POST", b.endpoint, hdrs, line, 3600, bridge_sse_cb, &col)
		}
	}
	defer mcpx_http_resp_destroy(&r)

	if req_gen == b.generation {
		if sid := mcpx_header(r.headers, "mcp-session-id"); len(sid) > 0 {
			delete(b.session_id)
			b.session_id = strings.clone(sid)
		}
	}

	if r.status < 0 {
		if has_id {
			msg := b.endpoint_fixed ? "MCP endpoint unreachable." : "Diri isn't running."
			append(replies, bridge_error_json(id_raw, -32000, msg, allocator))
		}
		return
	}
	if r.status == 202 do return

	emit_payload :: proc(b: ^Mcpx_Bridge, req_gen: u64, payload: string, replies: ^[dynamic]string, allocator: mem.Allocator) {
		trimmed := strings.trim_space(payload)
		if len(trimmed) == 0 do return
		if trimmed[0] == '[' {
			bv, berr := json.parse(transmute([]u8)trimmed, parse_integers = true, allocator = context.temp_allocator)
			if berr == .None {
				if arr, oka := bv.(json.Array); oka {
					for item in arr {
						if bytes, merr := json.marshal(item, allocator = context.temp_allocator); merr == nil {
							s := string(bytes)
							if req_gen == b.generation {
								if pv := bridge_protocol_version_of(s); len(pv) > 0 {
									delete(b.protocol_version)
									b.protocol_version = strings.clone(pv)
								}
							}
							append(replies, strings.clone(s, allocator))
						}
					}
					return
				}
			}
		}
		if req_gen == b.generation {
			if pv := bridge_protocol_version_of(trimmed); len(pv) > 0 {
				delete(b.protocol_version)
				b.protocol_version = strings.clone(pv)
			}
		}
		append(replies, strings.clone(trimmed, allocator))
	}

	if r.status >= 200 && r.status < 300 {
		if len(col.items) > 0 {
			for item in col.items do emit_payload(b, req_gen, item, replies, allocator)
			return
		}
		trimmed := strings.trim_space(r.body)
		if len(trimmed) > 0 && (trimmed[0] == '{' || trimmed[0] == '[') {
			emit_payload(b, req_gen, trimmed, replies, allocator)
		}
		return
	}

	// Non-2xx HTTP status: forward JSON-RPC error envelope if present, else synthesize one for requests.
	trimmed := strings.trim_space(r.body)
	if len(trimmed) > 0 && trimmed[0] == '{' {
		if ev, eerr := json.parse(transmute([]u8)trimmed, parse_integers = true, allocator = context.temp_allocator); eerr == .None {
			if eo, oko := ev.(json.Object); oko {
				if _, has_err := eo["error"]; has_err {
					append(replies, strings.clone(trimmed, allocator))
					return
				}
			}
		}
	}
	if has_id {
		append(replies, bridge_error_json(id_raw, -32603, fmt.tprintf("MCP endpoint responded with HTTP %d.", r.status), allocator))
	}
}

mcpx_bridge_main :: proc(slug: string) -> int {
	diri_posix_ignore_sigpipe()
	b := Mcpx_Bridge{
		slug          = strings.clone(slug),
		token         = strings.clone(os.get_env(MCPX_TOKEN_ENV, context.temp_allocator)),
		auth_header   = strings.clone(os.get_env(MCPX_AUTH_ENV, context.temp_allocator)),
		tool_exposure = strings.clone(os.get_env(MCPX_TOOL_EXPOSURE_ENV, context.temp_allocator)),
	}
	if fixed_url := strings.trim_space(os.get_env(MCPX_URL_ENV, context.temp_allocator)); len(fixed_url) > 0 {
		b.endpoint = strings.clone(fixed_url)
		b.endpoint_fixed = true
	}
	defer {
		mcpx_bridge_close(&b)
		mcpx_bridge_destroy(&b)
	}
	buf := make([dynamic]u8, 0, 64 * 1024)
	defer delete(buf)
	chunk: [65536]u8
	for {
		n, err := os.read(os.stdin, chunk[:])
		if err != nil || n <= 0 do break
		append(&buf, ..chunk[:n])
		for {
			nl := -1
			for byte_v, i in buf do if byte_v == '\n' {nl = i; break}
			if nl < 0 do break
			replies := make([dynamic]string, 0, 2, context.temp_allocator)
			mcpx_bridge_step(&b, string(buf[:nl]), &replies, context.temp_allocator)
			for rep in replies {
				_, _ = os.write(os.stdout, transmute([]u8)rep)
				_, _ = os.write(os.stdout, {'\n'})
			}
			remove_range(&buf, 0, nl + 1)
			free_all(context.temp_allocator)
		}
	}
	return 0
}

@(private = "file")
bridge_id :: proc(line: string) -> string {
	i := strings.index(line, `"id"`)
	if i < 0 do return ""
	rest := strings.trim_left_space(line[i + 4:])
	if !strings.has_prefix(rest, ":") do return ""
	rest = strings.trim_left_space(rest[1:])
	end := 0
	if strings.has_prefix(rest, `"`) {
		e := strings.index_byte(rest[1:], '"')
		if e < 0 do return ""
		return rest[:e + 2]
	}
	for end < len(rest) && (rest[end] == '-' || (rest[end] >= '0' && rest[end] <= '9')) do end += 1
	return rest[:end]
}
