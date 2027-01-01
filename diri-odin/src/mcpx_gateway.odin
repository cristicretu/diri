package diri

// The endpoint every agent Diri starts talks to for shared MCP servers (docs/mcp-proxy.md):
// Streamable HTTP on 127.0.0.1, one path per server, each answer one JSON message.
//
//   POST /mcp/<slug>     one server, its tools under its own name ("slack-team-a")
//   POST /mcp            the compact pair: find_tools and call_tool over every server
//   GET  /oauth/callback where the browser comes back after a sign-in (mcpx_oauth.odin)
//
// Every MCP request carries "Authorization: Bearer <token>" naming the agent's session, signed
// with the daemon's key (mcpx_session_token). A request with a browser's Origin, or for another
// Host, is refused, so a web page can't reach it either.
//
// The port is kept in mcp-gateway.json so agents started before a daemon upgrade still reach the
// next daemon. Threads: one supervisor (accepts, and stops idle local servers), one per connection.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sysport/posix"

// Agents open a few connections per server and leave them open, so 24 servers and three agents pass
// 64 at once. From MCPX_CONNS_KEEP on, a connection closes after its answer instead of waiting for
// the next request. At MCPX_CONNS_MAX new ones wait in the listen queue; none is ever dropped,
// because one of them can be the browser coming back from a sign-in.
MCPX_CONNS_KEEP :: 64
MCPX_CONNS_MAX  :: 1024
MCPX_FULL_MS    :: 50 // how often to look for a free place while full
MCPX_HEAD_MS    :: 10_000
MCPX_IDLE_CONN  :: 120_000
MCPX_BODY_LIMIT :: 8 << 20
MCPX_FIND_MAX   :: 40

Mcpx_Gateway :: struct {
	started:  bool,
	stopping: bool, // atomic
	sup:      ^thread.Thread,
	wake_r, wake_w: i32,
	port:     i32, // atomic; 0 while not listening
	conns:    i32, // atomic
	conns_max: i32, // atomic; 0: MCPX_CONNS_MAX (tests lower it)
	lfd:      i32,
}

mcpx_gateway_file :: proc(dir: string) -> string {return fmt.tprintf("%s/mcp-gateway.json", dir)}

// The port agents should use, from the file the daemon keeps (any process).
mcpx_gateway_port :: proc(dir: string) -> int {
	data, err := os.read_entire_file_from_path(mcpx_gateway_file(dir), context.temp_allocator)
	if err != nil do return 0
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return 0
	o, ok := v.(json.Object)
	if !ok do return 0
	p := json_obj_int(o, "port")
	return p > 0 && p < 65536 ? p : 0
}

// Daemon loop. Binds the port it used before when it can (agents already have it), else a new one.
mcpx_gateway_start :: proc() -> bool {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	gw := &s.gw
	if gw.started do return true
	want := mcpx_gateway_port(s.dir)
	lfd: i32 = -1
	if want > 0 {
		// A daemon being replaced lets go of it within moments.
		for _ in 0 ..< 20 {
			lfd = diri_phone_listen(0x7F000001, i32(want))
			if lfd != -2 do break
			diri_sleep_ms(100)
		}
	}
	if lfd < 0 do lfd = diri_phone_listen(0x7F000001, 0)
	if lfd < 0 {
		dlog("mcp gateway: couldn't listen on 127.0.0.1")
		return false
	}
	port := diri_phone_local_port(lfd)
	if port != i32(want) do _ = mcpx_write_private(mcpx_gateway_file(s.dir), fmt.tprintf("{{\"version\":1,\"port\":%d}}\n", port))
	gw.lfd = lfd
	gw.wake_r, gw.wake_w = mcpx_pipe()
	sync.atomic_store(&gw.stopping, false)
	sync.atomic_store(&gw.port, port)
	gw.sup = thread.create(supervisor)
	if gw.sup == nil {
		diri_fd_close(lfd)
		sync.atomic_store(&gw.port, 0)
		return false
	}
	gw.started = true
	thread.start(gw.sup)
	dlog("mcp gateway: listening on 127.0.0.1:%d", port)
	return true
}

mcpx_gateway_stop :: proc() {
	gw := &g_mcpx.gw
	if !gw.started do return
	sync.atomic_store(&gw.stopping, true)
	phone_wake_fd(gw.wake_w)
	thread.join(gw.sup)
	thread.destroy(gw.sup)
	gw.sup = nil
	for i := 0; i < 200 && sync.atomic_load(&gw.conns) > 0; i += 1 do diri_sleep_ms(5) // each sees `stopping` within its poll
	diri_fd_close(gw.lfd)
	diri_fd_close(gw.wake_r)
	diri_fd_close(gw.wake_w)
	sync.atomic_store(&gw.port, 0)
	gw.started = false
}

@(private = "file")
gateway_full :: proc(gw: ^Mcpx_Gateway) -> bool {
	most := sync.atomic_load(&gw.conns_max)
	return sync.atomic_load(&gw.conns) >= (most > 0 ? most : MCPX_CONNS_MAX)
}

@(private = "file")
supervisor :: proc(_: ^thread.Thread) {
	context = runtime.default_context()
	gw := &g_mcpx.gw
	timeout: i32 = -1
	for !sync.atomic_load(&gw.stopping) {
		free_all(context.temp_allocator)
		pfds := [2]posix.pollfd{{fd = posix.FD(gw.wake_r), events = {.IN}}, {fd = posix.FD(gw.lfd), events = {.IN}}}
		full := gateway_full(gw)
		_ = posix.poll(&pfds[0], full ? 1 : 2, full ? MCPX_FULL_MS : timeout)
		if sync.atomic_load(&gw.stopping) do break
		if pfds[0].revents != {} do phone_drain_fd(gw.wake_r)
		if full && gateway_full(gw) do continue
		if pfds[1].revents != {} do for !gateway_full(gw) {
			ip: u32
			fd := diri_phone_accept(gw.lfd, &ip)
			if fd < 0 do break
			if ip != 0x7F000001 {
				diri_fd_close(fd)
				continue
			}
			sync.atomic_add(&gw.conns, 1)
			if thread.create_and_start_with_poly_data(fd, conn_thread, self_cleanup = true) == nil {
				sync.atomic_sub(&gw.conns, 1)
				diri_fd_close(fd)
			}
		}
		// Local servers nobody used for a while are stopped; the poll sleeps until the next is due.
		next: i64 = -1
		now := dterm_now_ms()
		sync.mutex_lock(&g_mcpx.mu)
		ups := make([]^Mcpx_Up, len(g_mcpx.ups), context.temp_allocator)
		copy(ups, g_mcpx.ups[:])
		sync.mutex_unlock(&g_mcpx.mu)
		for up in ups {
			due := mcpx_up_stop_idle(up, now)
			if due >= 0 && (next < 0 || due < next) do next = due
		}
		timeout = next < 0 ? -1 : i32(clamp(next + 50, 1000, 60_000))
	}
}

// ── One connection ───────────────────────────────────────────────────────────

@(private = "file")
recv_more :: proc(fd: i32, buf: ^[dynamic]u8, deadline: i64) -> bool {
	gw := &g_mcpx.gw
	for {
		left := deadline - dterm_now_ms()
		if left <= 0 || sync.atomic_load(&gw.stopping) do return false
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		if posix.poll(&pfd, 1, i32(min(left, 1000))) <= 0 do continue
		chunk: [16384]u8 = ---
		n := posix.recv(posix.FD(fd), &chunk[0], len(chunk), {})
		if n > 0 {
			append(buf, ..chunk[:n])
			return true
		}
		if n < 0 && posix.errno() == .EINTR do continue
		return false
	}
}

@(private = "file")
Reply :: struct {
	status: int,
	ctype:  string,
	body:   string,
	extra:  string,
}

@(private = "file")
send_reply :: proc(fd: i32, r: Reply, keep: bool) -> bool {
	reason := r.status == 202 ? "Accepted" : (r.status == 302 ? "Found" : phone_reason(r.status))
	head := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n%s\r\n",
		r.status, reason, len(r.ctype) > 0 ? r.ctype : "application/json", len(r.body), keep ? "keep-alive" : "close", r.extra)
	return phone_send_all(fd, head) && (len(r.body) == 0 || phone_send_all(fd, r.body))
}

@(private = "file")
conn_thread :: proc(fd: i32) {
	context = runtime.default_context()
	gw := &g_mcpx.gw
	defer {
		diri_fd_close(fd)
		sync.atomic_sub(&gw.conns, 1)
	}
	diri_phone_send_timeout(fd, 30_000)
	buf := make([dynamic]u8, 0, 8192)
	defer delete(buf)
	for !sync.atomic_load(&gw.stopping) {
		free_all(context.temp_allocator)
		if len(buf) == 0 && !recv_more(fd, &buf, dterm_now_ms() + MCPX_IDLE_CONN) do return
		deadline := dterm_now_ms() + MCPX_HEAD_MS
		he := 0
		for {
			he = phone_head_end(buf[:])
			if he > 0 || len(buf) > PHONE_HEAD_MAX do break
			if !recv_more(fd, &buf, deadline) do return
		}
		if he == 0 {
			_ = send_reply(fd, {status = 400}, false)
			return
		}
		head := strings.clone(string(buf[:he]), context.temp_allocator)
		r: Phone_Request
		if st, ok := phone_parse_head(head, &r); !ok {
			_ = send_reply(fd, {status = st}, false)
			return
		}
		if r.body_len > MCPX_BODY_LIMIT {
			_ = send_reply(fd, {status = 413}, false)
			return
		}
		deadline = dterm_now_ms() + 30_000
		for len(buf) < he + r.body_len do if !recv_more(fd, &buf, deadline) do return
		r.body = buf[he:he + r.body_len]
		res := route(&r)
		keep := r.keep_alive && !sync.atomic_load(&gw.stopping) && sync.atomic_load(&gw.conns) < MCPX_CONNS_KEEP
		if !send_reply(fd, res, keep) || !keep do return
		remove_range(&buf, 0, he + r.body_len)
	}
}

// Host is this endpoint and no web page sent it.
@(private = "file")
local_request :: proc(r: ^Phone_Request) -> bool {
	port := sync.atomic_load(&g_mcpx.gw.port)
	host := phone_header(r, "host")
	ok_host := host == fmt.tprintf("127.0.0.1:%d", port) || host == fmt.tprintf("localhost:%d", port)
	origin := phone_header(r, "origin")
	return ok_host && (len(origin) == 0 || origin == "null")
}

// Returns the in-daemon Streamable HTTP endpoint for Diri's built-in tools (`POST /mcp/_diri`)
// when this daemon's gateway is listening for `sock_path`. Eliminates per-thread `--mcp` child processes.
mcpx_diri_http_endpoint :: proc(sock_path, session_id: string, allocator := context.temp_allocator) -> (url, token: string, ok: bool) {
	s := &g_mcpx
	if !s.loaded || len(s.diri_sock) == 0 || s.diri_sock != sock_path do return "", "", false
	port := sync.atomic_load(&s.gw.port)
	if port <= 0 do return "", "", false
	url = fmt.aprintf("http://127.0.0.1:%d/mcp/_diri", port, allocator = allocator)
	tok := mcpx_session_token(&s.key, len(session_id) > 0 ? session_id : "diri")
	token = strings.clone(tok, allocator)
	return url, token, true
}

@(private = "file")
mcpx_diri_builtin_rpc :: proc(session, body: string) -> (status: int, reply: string) {
	context.allocator = runtime.heap_allocator()
	srv := Mcp_Server{
		sock_path         = g_mcpx.diri_sock,
		caller_session_id = session == "diri" ? "" : session,
		cancelled         = &g_mcpx.gw.stopping,
	}
	res, has_reply := mcp_handle_jsonrpc_line(&srv, body, context.temp_allocator)
	if !has_reply do return 202, ""
	return 200, res
}

@(private = "file")
route :: proc(r: ^Phone_Request) -> Reply {
	if r.seg_count == 2 && r.segs[0] == "oauth" && r.segs[1] == "callback" && r.method == .Get {
		code, _ := phone_query(r, "code")
		state, _ := phone_query(r, "state")
		oerr, _ := phone_query(r, "error")
		odesc, _ := phone_query(r, "error_description")
		rep := mcpx_oauth_finish(state, code, oerr, odesc)
		extra := len(rep.location) > 0 ? fmt.tprintf("Location: %s\r\n", rep.location) : ""
		return {status = rep.status, ctype = "text/html; charset=utf-8", body = rep.body, extra = extra}
	}
	if r.seg_count < 1 || r.seg_count > 2 || r.segs[0] != "mcp" do return {status = 404}
	if !local_request(r) do return {status = 403}
	if r.method == .Delete do return {status = 200} // ending a session: there is none to end
	if r.method != .Post do return {status = 405, extra = "Allow: POST\r\n"}
	auth := phone_header(r, "authorization")
	if !strings.has_prefix(auth, "Bearer ") do return {status = 401, extra = "WWW-Authenticate: Bearer\r\n"}
	session, ok := mcpx_check_token(&g_mcpx.key, strings.trim_space(auth[len("Bearer "):]))
	if !ok do return {status = 401, extra = "WWW-Authenticate: Bearer\r\n"}
	slug := r.seg_count == 2 ? r.segs[1] : ""
	// Plugins may only call external MCP servers they were approved for, never Diri's control-plane tools or the compact all-servers endpoint.
	if strings.has_prefix(session, "plugin-") && (slug == "_diri" || len(slug) == 0) do return {status = 403}
	if slug == "_diri" && len(g_mcpx.diri_sock) > 0 {
		status, body := mcpx_diri_builtin_rpc(session, string(r.body))
		if status == 202 do return {status = 202}
		return {status = status, body = body}
	}
	exposure := phone_header(r, MCPX_EXPOSURE_HEADER)
	status, body := mcpx_rpc(session, slug, string(r.body), exposure)
	if status == 202 do return {status = 202}
	return {status = status, body = body}
}

// ── JSON-RPC from agents ─────────────────────────────────────────────────────

@(private = "file")
rpc_result :: proc(id, result: string) -> string {
	return fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, id, result)
}

@(private = "file")
rpc_error :: proc(id: string, code: int, msg: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, len(id) > 0 ? id : "null", code)
	json_write_str(&sb, msg)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
tool_text :: proc(text: string, is_error: bool) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"content":[{"type":"text","text":`)
	json_write_str(&sb, text)
	fmt.sbprintf(&sb, `}],"isError":%v}`, is_error)
	return strings.to_string(sb)
}

// Server `slug` (on), as id and display name. `by_name`: an agent may also use the name it shows.
@(private = "file")
lookup :: proc(slug: string, by_name := false) -> (id, name: string, ok: bool) {
	sync.mutex_guard(&g_mcpx.mu)
	srv := mcpx_find_slug(&g_mcpx.cfg, slug)
	if by_name && (srv == nil || !srv.enabled) {
		for &s in g_mcpx.cfg.servers do if s.enabled && strings.equal_fold(s.name, slug) {srv = &s; break}
	}
	if srv == nil || !srv.enabled do return "", "", false
	return strings.clone(srv.id, context.temp_allocator), strings.clone(srv.name, context.temp_allocator), true
}

mcpx_err_text :: proc(name: string, e: Mcpx_Err, detail: string) -> string {
	#partial switch e {
	case .Sign_In:
		return fmt.tprintf("%s needs a sign-in. Run /mcp in Diri (or call diri_mcp_server_change with action \"sign_in\") to sign in to %s.%s%s", name, name, len(detail) > 0 ? " " : "", detail)
	case .Off:
		return fmt.tprintf("%s is turned off in Diri.", name)
	}
	return fmt.tprintf("%s: %s", name, len(detail) > 0 ? detail : "it didn't answer.")
}

// One message from an agent. Returns the HTTP status and the JSON to send (202: nothing).
mcpx_rpc :: proc(session, slug, body: string, exposure := "") -> (status: int, reply: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	v, perr := json.parse(transmute([]u8)body, parse_integers = true, allocator = context.temp_allocator) // see mcpx_raw
	if perr != .None do return 400, rpc_error("", -32700, "Parse error")
	obj, is_obj := v.(json.Object)
	if !is_obj do return 400, rpc_error("", -32600, "Send one message per request")
	method := json_obj_str(obj, "method")
	idv := mcpx_raw(obj, "id")
	if len(idv) == 0 || len(method) == 0 do return 202, "" // a notification, or an answer to nothing we asked

	compact := len(slug) == 0
	id, name := "", "Diri"
	if !compact {
		ok: bool
		id, name, ok = lookup(slug)
		if !ok do return 404, rpc_error(idv, -32001, fmt.tprintf("No server named %s in Diri.", slug))
	}
	params := mcpx_raw(obj, "params")
	po, _ := obj["params"].(json.Object)

	switch method {
	case "initialize":
		ver := json_obj_str(po, "protocolVersion", MCPX_PROTOCOL)
		switch ver {
		case "2024-11-05", "2025-03-26", "2025-06-18":
		case: ver = MCPX_PROTOCOL
		}
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"protocolVersion":"%s","capabilities":{{"tools":{{"listChanged":false}}`, ver)
		if !compact do strings.write_string(&sb, `,"resources":{},"prompts":{}`)
		strings.write_string(&sb, `},"serverInfo":{"name":`)
		json_write_str(&sb, compact ? "diri-tools" : slug)
		strings.write_string(&sb, `,"version":"` + MCP_SERVER_VERSION + `"},"instructions":`)
		json_write_str(&sb, compact ? compact_instructions() : server_instructions(id, name))
		strings.write_byte(&sb, '}')
		return 200, rpc_result(idv, strings.to_string(sb))
	case "ping":
		return 200, rpc_result(idv, "{}")
	case "server/discover":
		// Newer clients ask this before `initialize` and fall back when it is unknown. Diri answers
		// `initialize` itself, so this is its answer to give too, the same for every server.
		return 200, rpc_error(idv, -32601, "Method not found")
	}

	if compact do return 200, compact_rpc(session, idv, method, po, exposure)

	up := mcpx_up_for(id)
	if method == "tools/list" {
		tools, e, d := mcpx_up_tools(up)
		if e != .None do return 200, rpc_error(idv, -32001, mcpx_err_text(name, e, d))
		return 200, rpc_result(idv, fmt.tprintf(`{{"tools":%s}}`, tools))
	}
	t0 := dterm_now_ms()
	tool := method == "tools/call" ? json_obj_str(po, "name") : ""
	fwd_params := params
	if len(tool) > 0 {
		targs, _ := po["arguments"].(json.Object)
		ok_send, rewritten, deny := whatsapp_gate_tool_call(session, id, tool, targs, params)
		if !ok_send {
			mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
			return 200, rpc_result(idv, tool_text(deny, true))
		}
		ok_im, rewritten_im, deny_im := imessage_gate_tool_call(session, id, tool, targs, rewritten)
		if !ok_im {
			mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
			return 200, rpc_result(idv, tool_text(deny_im, true))
		}
		ok_tg, rewritten_tg, deny_tg := telegram_gate_tool_call(session, id, tool, targs, rewritten_im)
		if !ok_tg {
			mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
			return 200, rpc_result(idv, tool_text(deny_tg, true))
		}
		ok_obs, obs_rewritten, obs_deny := obsidian_gate_tool_call(session, id, tool, targs, rewritten_tg)
		if !ok_obs {
			mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
			return 200, rpc_result(idv, tool_text(obs_deny, true))
		}
		fwd_params = obs_rewritten
	}
	resp, e, d := mcpx_up_request(up, method, fwd_params, session = session)
	defer delete(resp, runtime.heap_allocator())
	if e != .None {
		if len(tool) > 0 {
			mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
			return 200, rpc_result(idv, tool_text(mcpx_err_text(name, e, d), true))
		}
		return 200, rpc_error(idv, -32001, mcpx_err_text(name, e, d))
	}
	return 200, forward(idv, resp, session, id, tool, dterm_now_ms() - t0)
}

// The upstream answer with the agent's id in place of Diri's.
@(private = "file")
forward :: proc(idv, resp, session, server_id, tool: string, ms: i64) -> string {
	rv, perr := json.parse(transmute([]u8)resp, parse_integers = true, allocator = context.temp_allocator)
	ro, ok := rv.(json.Object)
	if perr != .None || !ok do return rpc_error(idv, -32603, "The server's answer wasn't MCP.")
	if _, has_err := ro["error"]; has_err {
		if len(tool) > 0 do mcpx_record_call(session, server_id, tool, ms, false)
		return fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":%s}}`, idv, mcpx_raw(ro, "error"))
	}
	if len(tool) > 0 {
		res, _ := ro["result"].(json.Object)
		mcpx_record_call(session, server_id, tool, ms, !json_obj_bool(res, "isError"))
	}
	result := mcpx_raw(ro, "result")
	return rpc_result(idv, len(result) > 0 ? result : "{}")
}

// ── Compact: two tools for every server ──────────────────────────────────────

@(private = "file")
compact_names :: proc() -> []string {
	sync.mutex_guard(&g_mcpx.mu)
	out := make([dynamic]string, 0, len(g_mcpx.cfg.servers), context.temp_allocator)
	for &s in g_mcpx.cfg.servers do if s.enabled do append(&out, fmt.tprintf("%s (%s)", s.slug, s.name))
	return out[:]
}

@(private = "file")
server_instructions :: proc(id, name: string) -> string {
	return fmt.tprintf("%s, shared by Diri.%s", name, agent_notes(id))
}

// What the presets of the servers that are on tell agents, each after a space. `id`: only that server's.
@(private = "file")
agent_notes :: proc(id := "") -> string {
	sync.mutex_guard(&g_mcpx.mu)
	sb := strings.builder_make(context.temp_allocator)
	for p in MCPX_PRESETS {
		if len(p.agent_note) == 0 do continue
		for &s in g_mcpx.cfg.servers {
			if !s.enabled || (len(id) > 0 && s.id != id) do continue
			q, has := mcpx_preset_by_url(s.url) // also when it was added by its address
			if !has || q.key != p.key do continue
			strings.write_byte(&sb, ' ')
			strings.write_string(&sb, p.agent_note)
			break // two accounts, one note
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
compact_instructions :: proc() -> string {
	names := compact_names()
	if len(names) == 0 do return "No MCP servers are on in Diri."
	return fmt.tprintf("Tools from these MCP servers: %s. Call find_tools to see what a server offers and what arguments a tool takes, then call_tool to run one.%s", strings.join(names, ", ", context.temp_allocator), agent_notes())
}

COMPACT_TOOLS :: `[{"name":"find_tools","description":"Search the tools of the MCP servers Diri shares. Returns matching tools with their servers and, for a short list, their input schemas.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Words to look for in tool names and descriptions. Empty lists every tool."},"server":{"type":"string","description":"Only this server."}}}},{"name":"call_tool","description":"Run a tool found with find_tools.","inputSchema":{"type":"object","properties":{"server":{"type":"string"},"name":{"type":"string"},"arguments":{"type":"object"}},"required":["server","name"]}}]`

DEFERRED_TOOLS :: `[{"name":"tool_search","description":"Search deferred tools across Diri's shared MCP servers by keyword. Returns ranked tools with sanitized input schemas within an 8 KB response budget.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Keywords to match against tool names, server slugs, and descriptions."},"server":{"type":"string","description":"Optional server slug or display name filter."}}}},{"name":"tool_call","description":"Run a tool discovered via tool_search.","inputSchema":{"type":"object","properties":{"server":{"type":"string"},"name":{"type":"string"},"arguments":{"type":"object"}},"required":["server","name"]}}]`

@(private = "file")
compact_rpc :: proc(session, idv, method: string, po: json.Object, exposure := "") -> string {
	switch method {
	case "tools/list":
		if strings.equal_fold(exposure, "deferred") || strings.equal_fold(exposure, "deferred-proxy") {
			return rpc_result(idv, `{"tools":` + DEFERRED_TOOLS + `}`)
		}
		return rpc_result(idv, `{"tools":` + COMPACT_TOOLS + `}`)
	case "tools/call":
		args, _ := po["arguments"].(json.Object)
		switch json_obj_str(po, "name") {
		case "find_tools", "tool_search":
			return rpc_result(idv, tool_text(compact_find(session, json_obj_str(args, "query"), json_obj_str(args, "server")), false))
		case "call_tool", "tool_call":
			slug := json_obj_str(args, "server")
			tool := json_obj_str(args, "name", json_obj_str(args, "tool")) // agents guess "tool" too
			if len(slug) == 0 {
				if slash := strings.index_byte(tool, '/'); slash > 0 && slash + 1 < len(tool) {
					slug = tool[:slash]
					tool = tool[slash + 1:]
				}
			}
			id, name, ok := lookup(slug, by_name = true)
			if !ok do return rpc_result(idv, tool_text(fmt.tprintf("No server named %s. Servers: %s.", slug, strings.join(compact_names(), ", ", context.temp_allocator)), true))
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"name":`)
			json_write_str(&sb, tool)
			a := mcpx_raw(args, "arguments")
			strings.write_string(&sb, `,"arguments":`)
			strings.write_string(&sb, len(a) > 0 && a != "null" ? a : "{}")
			strings.write_byte(&sb, '}')
			t0 := dterm_now_ms()
			targs, _ := args["arguments"].(json.Object)
			call_params := strings.to_string(sb)
			ok_send, rewritten, deny := whatsapp_gate_tool_call(session, id, tool, targs, call_params)
			if !ok_send {
				mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
				return rpc_result(idv, tool_text(deny, true))
			}
			ok_im, rewritten_im, deny_im := imessage_gate_tool_call(session, id, tool, targs, rewritten)
			if !ok_im {
				mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
				return rpc_result(idv, tool_text(deny_im, true))
			}
			ok_tg, rewritten_tg, deny_tg := telegram_gate_tool_call(session, id, tool, targs, rewritten_im)
			if !ok_tg {
				mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
				return rpc_result(idv, tool_text(deny_tg, true))
			}
			ok_obs, obs_rewritten, obs_deny := obsidian_gate_tool_call(session, id, tool, targs, rewritten_tg)
			if !ok_obs {
				mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
				return rpc_result(idv, tool_text(obs_deny, true))
			}
			resp, e, d := mcpx_up_request(mcpx_up_for(id), "tools/call", obs_rewritten, session = session)
			defer delete(resp, runtime.heap_allocator())
			if e != .None {
				mcpx_record_call(session, id, tool, dterm_now_ms() - t0, false)
				return rpc_result(idv, tool_text(mcpx_err_text(name, e, d), true))
			}
			return forward(idv, resp, session, id, tool, dterm_now_ms() - t0)
		}
		return rpc_result(idv, tool_text("Unknown tool. Use find_tools/tool_search or call_tool/tool_call.", true))
	}
	return rpc_error(idv, -32601, fmt.tprintf("Method not found: %s", method))
}

// Ranked, byte-budgeted tool search across enabled servers (matching T3 Code's McpToolExposure).
@(private = "file")
compact_find :: proc(session, query, only: string) -> string {
	Srv :: struct {id, slug, name: string}
	list := make([dynamic]Srv, 0, 8, context.temp_allocator)
	sync.mutex_lock(&g_mcpx.mu)
	for &s in g_mcpx.cfg.servers do if s.enabled && !s.plugin_off && (len(only) == 0 || s.slug == only || strings.equal_fold(s.name, only)) {
		append(&list, Srv{strings.clone(s.id, context.temp_allocator), strings.clone(s.slug, context.temp_allocator), strings.clone(s.name, context.temp_allocator)})
	}
	sync.mutex_unlock(&g_mcpx.mu)
	problems := make([dynamic]string, 0, 2, context.temp_allocator)
	if len(only) > 0 && len(list) == 0 do append(&problems, fmt.tprintf("No server named %s. Servers: %s.", only, strings.join(compact_names(), ", ", context.temp_allocator)))
	searchable := make([dynamic]Mcpx_Searchable_Tool, 0, 32, context.temp_allocator)
	for s in list {
		tools, e, d := mcpx_up_tools(mcpx_up_for(s.id))
		if e != .None {
			append(&problems, mcpx_err_text(s.name, e, d))
			continue
		}
		v, perr := json.parse(transmute([]u8)tools, parse_integers = true, allocator = context.temp_allocator)
		arr, ok := v.(json.Array)
		if perr != .None || !ok do continue
		for t in arr {
			to, is_o := t.(json.Object)
			if !is_o do continue
			schema := mcpx_raw(to, "inputSchema")
			append(&searchable, Mcpx_Searchable_Tool{
				server            = s.slug,
				server_name       = s.name,
				name              = json_obj_str(to, "name"),
				title             = json_obj_str(to, "title"),
				description       = json_obj_str(to, "description"),
				input_schema_json = len(schema) > 0 ? schema : `{"type":"object","properties":{}}`,
			})
		}
	}
	result_json, matched_keys := mcpx_exposure_search_json(searchable[:], query, problems[:], allocator = context.temp_allocator)
	if len(session) > 0 && len(matched_keys) > 0 {
		mcpx_exposure_store_record(&g_mcpx.exposure, session, matched_keys)
	}
	return result_json
}

_ :: time
