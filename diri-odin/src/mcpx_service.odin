package diri

// The daemon's side of shared MCP servers (docs/mcp-proxy.md): the list and its secrets in memory,
// one upstream connection per server (mcpx_upstream.odin), the endpoint agents talk to
// (mcpx_gateway.odin), sign-in (mcpx_oauth.odin), and the ops the app sends from Settings.
//
// Threads. The gateway's threads and the upstream readers touch shared state only under g_mcpx.mu
// (list, secrets, sign-ins) or an upstream's own lock. News for the app goes through a pipe the
// daemon loop polls (mcpx_daemon_fd), which then broadcasts one "mcpx" event; nothing here writes
// to an app's socket from another thread.
//
// With no servers there is no thread, no socket and no file read after boot.

import "base:runtime"
import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../sysport/posix"

MCPX_ACTIVITY_MAX :: 64

// A tool call as the window can show it: which agent, which server and tool, how it went. Never
// the arguments or the result.
Mcpx_Activity :: struct {
	at_ms:   i64,
	session: string, // heap
	server:  string, // heap: the server's id
	tool:    string, // heap
	ms:      i64,
	ok:      bool,
}

Mcpx_Service :: struct {
	mu:        sync.Mutex,
	loaded:    bool,
	dir:       string, // heap: where the files live (never re-read from HOME on another thread)
	diri_sock: string, // heap: daemon UDS path served over HTTP at POST /mcp/_diri (empty when disabled)
	cfg:       Mcpx_Config,
	secrets:   Mcpx_Secrets,
	ups:       [dynamic]^Mcpx_Up, // kept for the daemon's life: a server removed just stops
	flows:     [dynamic]Mcpx_Flow, // sign-ins waiting for their browser (mcpx_oauth.odin)
	chain:     Mcpx_Chain,         // single-tab multi-server sign-in queue (mcpx_oauth.odin)
	key:       [32]u8,             // signs the tokens agents get
	main_r, main_w: i32,           // wakes the daemon loop
	dirty:     bool,               // atomic: an "mcpx" event is due
	open_url:  string,             // a sign-in page for the app to open
	notice:    string,             // a sign-in that failed, in words
	activity:          [dynamic]Mcpx_Activity,
	refresh_states:    [dynamic]Mcpx_Refresh_State, // proactive OAuth refresh scheduling & backoff (mcpx_oauth.odin)
	last_refresh_scan: i64,                         // unix seconds of last proactive refresh scan
	exposure:          Mcpx_Exposure_Store,         // per-session deferred tool_search discovery state
	gw:                Mcpx_Gateway,
}

g_mcpx: Mcpx_Service

// ── Boot ─────────────────────────────────────────────────────────────────────

// Daemon loop. Reads the list; starts the gateway when there is something to serve (shared servers or built-in /mcp/_diri).
mcpx_boot :: proc(dir: string, sock_path := "") {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	if s.loaded do return
	s.dir = strings.clone(dir)
	if len(sock_path) > 0 do s.diri_sock = strings.clone(sock_path)
	s.main_r, s.main_w = mcpx_pipe()
	_ = mcpx_config_load(dir, &s.cfg, read = store_open)
	mcpx_secrets_load(dir, &s.secrets)
	mcpx_key_load(dir, &s.key, true)
	s.loaded = true
	if len(s.cfg.servers) > 0 || len(s.diri_sock) > 0 do _ = mcpx_gateway_start()
}

mcpx_shutdown :: proc() {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	if !s.loaded do return
	mcpx_cb_stop()
	mcpx_gateway_stop()
	mcpx_elicit_shutdown()
	mcpx_exposure_store_destroy(&s.exposure)
	whatsapp_pair_cancel()
	telegram_pair_cancel()
	for up in s.ups do mcpx_up_reset(up)
	sync.mutex_lock(&s.mu)
	mcpx_config_destroy(&s.cfg)
	mcpx_secrets_destroy(&s.secrets)
	for &f in s.flows do mcpx_flow_destroy(&f)
	delete(s.flows)
	mcpx_chain_destroy(&s.chain)
	for &a in s.activity do activity_destroy(&a)
	delete(s.activity)
	for &rs in s.refresh_states do delete(rs.server_id)
	delete(s.refresh_states)
	delete(s.open_url)
	delete(s.notice)
	sync.mutex_unlock(&s.mu)
	diri_fd_close(s.main_r)
	diri_fd_close(s.main_w)
	delete(s.dir)
	delete(s.diri_sock)
	// The upstream records stay: a reader thread may still hold one.
	s.cfg, s.secrets, s.flows, s.activity, s.refresh_states, s.last_refresh_scan, s.open_url, s.notice, s.dir, s.diri_sock = {}, {}, nil, nil, nil, 0, "", "", "", ""
	s.main_r, s.main_w = -1, -1
	s.loaded = false
}

@(private = "file")
activity_destroy :: proc(a: ^Mcpx_Activity) {
	delete(a.session)
	delete(a.server)
	delete(a.tool)
}

// A non-blocking, close-on-exec pipe for waking a poll.
mcpx_pipe :: proc() -> (r, w: i32) {
	p: [2]posix.FD
	if posix.pipe(&p) != .OK do return -1, -1
	for f in p do remote_fd_flags(f, true)
	return i32(p[0]), i32(p[1])
}

// Something the app shows changed: wake the daemon loop to send it.
mcpx_changed :: proc() {
	s := &g_mcpx
	if !sync.atomic_exchange(&s.dirty, true) && s.main_w > 0 do phone_wake_fd(s.main_w)
}

mcpx_daemon_fd :: proc() -> i32 {
	return g_mcpx.loaded ? g_mcpx.main_r : -1
}

mcpx_daemon_tick :: proc(d: ^Daemon) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	if !s.loaded do return
	phone_drain_fd(s.main_r)
	was_dirty := sync.atomic_exchange(&s.dirty, false)
	sync.mutex_lock(&s.mu)
	url := s.open_url
	s.open_url = ""
	sync.mutex_unlock(&s.mu)
	if len(url) > 0 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcpx_open","url":`)
		json_write_str(&sb, url)
		strings.write_byte(&sb, '}')
		daemon_broadcast_line(d, strings.to_string(sb))
		delete(url)
	}
	if was_dirty {
		daemon_broadcast_line(d, mcpx_state_event())
		setup_cards_reconcile_mcp(d)
	}
	mcpx_elicit_daemon_tick(d)
	whatsapp_daemon_tick(d)
	imessage_daemon_tick(d)
	telegram_daemon_tick(d)
	obsidian_daemon_tick(d)
}

// ── The gateway's key and the tokens agents get ──────────────────────────────

mcpx_key_path :: proc(dir: string) -> string {return fmt.tprintf("%s/mcp-gateway.key", dir)}

// Reads the key, making it once when asked. False: there is none (or it can't be read).
mcpx_key_load :: proc(dir: string, key: ^[32]u8, create: bool) -> bool {
	if data, err := os.read_entire_file_from_path(mcpx_key_path(dir), context.temp_allocator); err == nil {
		if raw, ok := hex.decode(transmute([]u8)strings.trim_space(string(data)), context.temp_allocator); ok && len(raw) == 32 {
			copy(key[:], raw)
			return true
		}
	}
	if !create do return false
	crypto.rand_bytes(key[:])
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	return mcpx_write_private(mcpx_key_path(dir), string(hex.encode(key[:], context.temp_allocator)))
}

// What an agent of `session` puts in its Authorization header: the session, signed. The gateway
// checks the signature, so a token can't be made up or moved to another session's name.
mcpx_session_token :: proc(key: ^[32]u8, session: string, allocator := context.temp_allocator) -> string {
	sid := len(session) > 0 ? session : "-"
	tag: [32]u8
	hmac.sum(.SHA256, tag[:], transmute([]u8)strings.concatenate({"mcpx1 ", sid}, context.temp_allocator), key[:])
	return fmt.aprintf("dmcp1.%s.%s", sid, string(hex.encode(tag[:16], context.temp_allocator)), allocator = allocator)
}

// The session a token was made for, if its signature holds.
mcpx_check_token :: proc(key: ^[32]u8, token: string) -> (session: string, ok: bool) {
	if !strings.has_prefix(token, "dmcp1.") do return "", false
	rest := token[len("dmcp1."):]
	dot := strings.last_index_byte(rest, '.')
	if dot <= 0 do return "", false
	sid := rest[:dot]
	want := mcpx_session_token(key, sid)
	if len(want) != len(token) do return "", false
	if crypto.compare_constant_time(transmute([]u8)want, transmute([]u8)token) != 1 do return "", false
	return sid, true
}

// ── Reading the list from other threads ──────────────────────────────────────

// A copy of server `id` (temp) when it exists and is on.
mcpx_server_snapshot :: proc(id: string) -> (srv: Mcpx_Server, ok: bool) {
	s := &g_mcpx
	sync.mutex_guard(&s.mu)
	p := mcpx_find(&s.cfg, id)
	if p == nil || !p.enabled do return {}, false
	return mcpx_server_clone(p^, context.temp_allocator), true
}

// Headers that carry a remote server's credentials (temp). An OAuth token close to its end is
// refreshed first.
mcpx_auth_headers :: proc(srv: ^Mcpx_Server) -> []string {
	s := &g_mcpx
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	switch srv.auth {
	case .None, .Qr:
	case .Headers:
		sync.mutex_guard(&s.mu)
		if sec := mcpx_secret_for(&s.secrets, srv.id); sec != nil {
			for h in sec.headers do append(&out, fmt.tprintf("%s: %s", h.key, h.value))
		}
	case .OAuth:
		sync.mutex_lock(&s.mu)
		access, refresh: string
		expires: i64
		if sec := mcpx_secret_for(&s.secrets, srv.id); sec != nil {
			access = strings.clone(sec.token.access, context.temp_allocator)
			refresh = sec.token.refresh
			expires = sec.token.expires_at
		}
		can_refresh := len(refresh) > 0
		sync.mutex_unlock(&s.mu)
		if expires > 0 && expires - 60 < diri_now_unix() && can_refresh && mcpx_oauth_refresh(srv.id) {
			sync.mutex_lock(&s.mu)
			if sec := mcpx_secret_for(&s.secrets, srv.id); sec != nil do access = strings.clone(sec.token.access, context.temp_allocator)
			sync.mutex_unlock(&s.mu)
		}
		if len(access) > 0 do append(&out, strings.concatenate({"Authorization: Bearer ", access}, context.temp_allocator))
	}
	return out[:]
}

// A local server's environment values (temp).
mcpx_server_env :: proc(id: string) -> []Mcpx_Pair {
	s := &g_mcpx
	sync.mutex_guard(&s.mu)
	sec := mcpx_secret_for(&s.secrets, id)
	if sec == nil do return nil
	out := make([]Mcpx_Pair, len(sec.env), context.temp_allocator)
	for e, i in sec.env do out[i] = {strings.clone(e.key, context.temp_allocator), strings.clone(e.value, context.temp_allocator)}
	return out
}

// The connection for server `id`, made on first use.
mcpx_up_for :: proc(id: string) -> ^Mcpx_Up {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	sync.mutex_guard(&s.mu)
	for up in s.ups do if up.id == id do return up
	up := new(Mcpx_Up)
	up.id = strings.clone(id)
	append(&s.ups, up)
	return up
}

mcpx_up_find :: proc(id: string) -> ^Mcpx_Up {
	s := &g_mcpx
	sync.mutex_guard(&s.mu)
	for up in s.ups do if up.id == id do return up
	return nil
}

mcpx_record_server_tools :: proc(id: string, count: int) {
	context.allocator = runtime.heap_allocator()
	s := &g_mcpx
	if !s.loaded || len(id) == 0 do return
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if srv := mcpx_find(&s.cfg, id); srv != nil && srv.cached_tools != count {
		srv.cached_tools = max(0, count)
		save_cfg()
	}
}

mcpx_record_call :: proc(session, server, tool: string, ms: i64, ok: bool) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	sync.mutex_lock(&s.mu)
	if len(s.activity) >= MCPX_ACTIVITY_MAX {
		activity_destroy(&s.activity[0])
		ordered_remove(&s.activity, 0)
	}
	append(&s.activity, Mcpx_Activity{at_ms = diri_now_unix() * 1000, session = strings.clone(session), server = strings.clone(server), tool = strings.clone(tool), ms = ms, ok = ok})
	sync.mutex_unlock(&s.mu)
	mcpx_changed()
}

// ── What the app sees ────────────────────────────────────────────────────────

mcpx_status_name :: proc(st: Mcpx_Status) -> string {
	switch st {
	case .Idle:       return "idle"
	case .Connecting: return "connecting"
	case .Ready:      return "ready"
	case .Sign_In:    return "sign_in"
	case .Failed:     return "failed"
	}
	return "idle"
}

// The "mcpx" event: the list with each server's state. Secret values never leave the daemon.
mcpx_state_event :: proc(allocator := context.temp_allocator) -> string {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	Row :: struct {
		json:         string, // the server's fields, without the closing brace
		id:           string,
		signed:       bool,
		has_creds:    bool,
		enabled:      bool,
		cached_tools: int,
	}
	rows := make([dynamic]Row, 0, 8, context.temp_allocator)
	tail := strings.builder_make(context.temp_allocator)
	sync.mutex_lock(&s.mu)
	only_diri := s.cfg.only_diri
	cfg_compact := s.cfg.compact
	cfg_compact_manual := s.cfg.compact_manual
	gw_port := sync.atomic_load(&s.gw.port)
	for &srv in s.cfg.servers {
		if srv.plugin_off do continue
		one := strings.builder_make(context.temp_allocator)
		mcpx_write_server_json(&one, &srv)
		j := strings.to_string(one)
		sec := mcpx_secret_for(&s.secrets, srv.id)
		is_signed := false
		has_creds := true
		if srv.auth == .Qr {
			if telegram_is_preset_server(&srv) {
				is_signed = telegram_is_paired(s.dir, srv.id)
				has_creds = telegram_has_credentials_locked(s, srv.id)
			} else {
				is_signed = whatsapp_is_paired(s.dir, srv.id)
			}
		} else {
			is_signed = sec != nil && len(sec.token.access) > 0
		}
		append(&rows, Row{
			json         = j[:len(j) - 1],
			id           = strings.clone(srv.id, context.temp_allocator),
			signed       = is_signed,
			has_creds    = has_creds,
			enabled      = srv.enabled,
			cached_tools = srv.cached_tools,
		})
	}
	strings.write_string(&tail, "]")
	if qa, qsrv, qst, qcode := whatsapp_pair_snapshot(); qa {
		strings.write_string(&tail, `,"qr":{"preset":"whatsapp","server":`)
		json_write_str(&tail, qsrv)
		strings.write_string(&tail, `,"status":`)
		json_write_str(&tail, qst)
		strings.write_string(&tail, `,"code":`)
		json_write_str(&tail, qcode)
		strings.write_byte(&tail, '}')
	} else if tqa, tqsrv, tqst, tqcode, tqhint, tqerr := telegram_pair_snapshot(); tqa {
		strings.write_string(&tail, `,"qr":{"preset":"telegram","server":`)
		json_write_str(&tail, tqsrv)
		strings.write_string(&tail, `,"status":`)
		json_write_str(&tail, tqst)
		strings.write_string(&tail, `,"code":`)
		json_write_str(&tail, tqcode)
		if len(tqhint) > 0 {
			strings.write_string(&tail, `,"hint":`)
			json_write_str(&tail, tqhint)
		}
		if len(tqerr) > 0 {
			strings.write_string(&tail, `,"error":`)
			json_write_str(&tail, tqerr)
		}
		strings.write_byte(&tail, '}')
	}
	if key := connector_downloading(); len(key) > 0 {
		strings.write_string(&tail, `,"downloading":`)
		json_write_str(&tail, key)
	}
	if len(s.notice) > 0 {
		strings.write_string(&tail, `,"notice":`)
		json_write_str(&tail, s.notice)
		delete(s.notice)
		s.notice = ""
	}
	strings.write_string(&tail, `,"activity":[`)
	for a, i in s.activity {
		if i > 0 do strings.write_byte(&tail, ',')
		fmt.sbprintf(&tail, `{{"at":%d,"ms":%d,"ok":%v,"session":`, a.at_ms, a.ms, a.ok)
		json_write_str(&tail, a.session)
		strings.write_string(&tail, `,"server":`)
		json_write_str(&tail, a.server)
		strings.write_string(&tail, `,"tool":`)
		json_write_str(&tail, a.tool)
		strings.write_byte(&tail, '}')
	}
	strings.write_string(&tail, "]}")
	sync.mutex_unlock(&s.mu)
	// Each connection's state, read after the list's lock is let go (upstream locks come second).
	total_tools := 0
	row_states := make([dynamic]struct{st: Mcpx_Status, err: string, tools: int}, len(rows), context.temp_allocator)
	for r, i in rows {
		st: Mcpx_Status = .Idle
		err := ""
		tools := 0
		if up := mcpx_up_find(r.id); up != nil do st, err, tools = mcpx_up_status(up)
		row_states[i] = {st, err, tools}
		if r.enabled {
			tc := tools > 0 ? tools : r.cached_tools
			if tc > 0 do total_tools += tc
		}
	}
	tmp_cfg := Mcpx_Config{compact = cfg_compact, compact_manual = cfg_compact_manual}
	_, compact_auto := mcpx_exposure_effective(&tmp_cfg, total_tools)
	out := strings.builder_make(allocator)
	fmt.sbprintf(&out, `{{"ev":"mcpx","only_diri":%v,"compact":%v,"compact_manual":%v,"compact_auto":%v,"total_tools":%d,"tool_threshold":%d,"port":%d,"servers":[`,
		only_diri, cfg_compact, cfg_compact_manual, compact_auto, total_tools, MCPX_TOOL_EXPOSURE_THRESHOLD, gw_port)
	for r, i in rows {
		if i > 0 do strings.write_byte(&out, ',')
		rs := row_states[i]
		strings.write_string(&out, r.json)
		fmt.sbprintf(&out, `,"signed_in":%v,"has_creds":%v,"status":"%s","tools":%d,"error":`, r.signed, r.has_creds, mcpx_status_name(rs.st), rs.tools)
		json_write_str(&out, rs.err)
		strings.write_byte(&out, '}')
	}
	strings.write_string(&out, strings.to_string(tail))
	return strings.to_string(out)
}

// ── Ops from the app (daemon loop) ───────────────────────────────────────────

@(private = "file")
save_cfg :: proc() {
	s := &g_mcpx
	_ = mcpx_config_save(s.dir, &s.cfg)
}

@(private = "file")
save_secrets :: proc() {
	s := &g_mcpx
	_ = mcpx_secrets_save(s.dir, &s.secrets)
}

mcpx_new_id :: proc(allocator := context.allocator) -> string {
	b: [6]u8
	crypto.rand_bytes(b[:])
	return fmt.aprintf("m%s", string(hex.encode(b[:], context.temp_allocator)), allocator = allocator)
}

// Server fields from an op ("server": {...}); `prev` keeps what the op leaves out.
@(private = "file")
apply_fields :: proc(c: ^Mcpx_Config, srv: ^Mcpx_Server, o: json.Object) {
	set :: proc(dst: ^string, o: json.Object, key: string) {
		if v, ok := o[key].(json.String); ok do replace_str(dst, strings.trim_space(v))
	}
	set(&srv.name, o, "name")
	set(&srv.preset, o, "preset")
	set(&srv.url, o, "url")
	set(&srv.command, o, "command")
	set(&srv.client_id, o, "client_id")
	if v, ok := o["callback_port"]; ok {
		#partial switch n in v {
		case json.Integer: srv.callback_port = int(n)
		case json.Float:   srv.callback_port = int(n)
		}
	}
	set(&srv.scopes, o, "scopes")
	if a, ok := o["args"].(json.Array); ok {
		for x in srv.args do delete(x)
		clear(&srv.args)
		for e in a do if es, is_s := e.(json.String); is_s do append(&srv.args, strings.clone(es))
	}
	if v, ok := o["enabled"].(json.Boolean); ok do srv.enabled = v
	if v, ok := o["auth"].(json.String); ok do srv.auth = mcpx_auth_from(v)
	if len(srv.command) > 0 do replace_str(&srv.url, "")
	if len(srv.name) == 0 do replace_str(&srv.name, len(srv.url) > 0 ? url_host(srv.url) : srv.command)
}

// Stores header / environment values from an op ("headers": {...}, "env": {...}); an empty value
// removes that key. The server's list of key names follows.
@(private = "file")
apply_secrets :: proc(s: ^Mcpx_Service, srv: ^Mcpx_Server, o: json.Object) -> bool {
	changed := false
	for field in ([]string{"headers", "env"}) {
		po, ok := o[field].(json.Object)
		if !ok do continue
		sec := mcpx_secret_for(&s.secrets, srv.id, true)
		list := field == "headers" ? &sec.headers : &sec.env
		for k, v in po {
			vs, is_s := v.(json.String)
			if !is_s || len(k) == 0 || strings.contains_any(k, ":\r\n=") || strings.contains_any(vs, "\r\n") do continue
			found := -1
			for e, i in list do if e.key == k do found = i
			if found >= 0 {
				delete(list[found].key)
				delete(list[found].value)
				ordered_remove(list, found)
			}
			if len(vs) > 0 do append(list, Mcpx_Pair{strings.clone(k), strings.clone(vs)})
			changed = true
		}
	}
	if changed {
		for k in srv.secret_keys do delete(k)
		clear(&srv.secret_keys)
		if sec := mcpx_secret_for(&s.secrets, srv.id); sec != nil {
			for e in sec.headers do append(&srv.secret_keys, strings.clone(e.key))
			for e in sec.env do append(&srv.secret_keys, strings.clone(e.key))
		}
	}
	return changed
}

// True when `op` was one of these.
mcpx_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> bool {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	if !strings.has_prefix(op, "mcpx_") do return false
	if !s.loaded do mcpx_boot(diri_data_dir(context.temp_allocator))
	reset_id := ""
	switch op {
	case "mcpx_get":
		cwd := json_obj_str(obj, "cwd")
		daemon_send_line(client_fd, mcpx_state_event())
		daemon_send_line(client_fd, mcpx_imports_event(cwd))
		return true

	case "mcpx_upsert":
		so, ok := obj["server"].(json.Object)
		if !ok do return true
		sync.mutex_lock(&s.mu)
		id := json_obj_str(so, "id")
		srv := mcpx_find(&s.cfg, id)
		if srv == nil {
			if len(s.cfg.servers) >= MCPX_SERVERS_MAX {
				sync.mutex_unlock(&s.mu)
				return true
			}
			n := Mcpx_Server{id = mcpx_new_id(), enabled = true}
			if p, has := mcpx_preset(json_obj_str(so, "preset")); has {
				n.name = strings.clone(p.name)
				n.url = strings.clone(p.url)
				n.auth = p.auth
				if len(p.client_id) > 0 do n.client_id = strings.clone(p.client_id)
				n.callback_port = p.callback_port
			}
			apply_fields(&s.cfg, &n, so)
			if len(n.url) == 0 && len(n.command) == 0 && n.preset != WHATSAPP_PRESET_KEY && n.preset != IMESSAGE_PRESET_KEY && n.preset != TELEGRAM_PRESET_KEY && n.preset != OBSIDIAN_PRESET_KEY {
				mcpx_server_destroy(&n)
				sync.mutex_unlock(&s.mu)
				return true
			}
			// Match preset OAuth client if URL matches a known service without an explicit client ID.
			if len(n.url) > 0 && len(n.client_id) == 0 {
				if p, has := mcpx_preset_by_url(n.url); has {
					if len(p.client_id) > 0 do n.client_id = strings.clone(p.client_id)
					if n.callback_port == 0 do n.callback_port = p.callback_port
				}
			}
			n.slug = mcpx_make_slug(&s.cfg, n.name, n.id)
			append(&s.cfg.servers, n)
			srv = &s.cfg.servers[len(s.cfg.servers) - 1]
		} else {
			old_name := strings.clone(srv.name, context.temp_allocator)
			old_url := strings.clone(srv.url, context.temp_allocator)
			old_cmd := strings.clone(srv.command, context.temp_allocator)
			old_args := strings.join(srv.args[:], "\x00", context.temp_allocator)
			apply_fields(&s.cfg, srv, so)
			new_args := strings.join(srv.args[:], "\x00", context.temp_allocator)
			if srv.plugin_off && srv.enabled { // wanted without the plugin that brought it: it is the person's own now
				replace_str(&srv.plugin, "")
				srv.plugin_off, srv.plugin_was_on = false, false
			}
			if srv.name != old_name {
				delete(srv.slug)
				srv.slug = mcpx_make_slug(&s.cfg, srv.name, srv.id)
			}
			if srv.url != old_url || srv.command != old_cmd || new_args != old_args || !srv.enabled do reset_id = strings.clone(srv.id, context.temp_allocator)
		}
		if apply_secrets(s, srv, so) {
			save_secrets()
			reset_id = strings.clone(srv.id, context.temp_allocator)
		}
		save_cfg()
		sync.mutex_unlock(&s.mu)

	case "mcpx_delete":
		id := json_obj_str(obj, "id")
		was_wa := false
		was_tg := false
		base_dir := ""
		tg_api_id := ""
		tg_api_hash := ""
		sync.mutex_lock(&s.mu)
		base_dir = strings.clone(s.dir, context.temp_allocator)
		for &srv, i in s.cfg.servers do if srv.id == id {
			if len(srv.plugin) > 0 { // it comes with a plugin, and would only be back: off, without its keys
				srv.enabled = false
				srv.plugin_was_on = false
				for k in srv.secret_keys do delete(k)
				clear(&srv.secret_keys)
				break
			}
			was_wa = whatsapp_is_preset_server(&srv)
			was_tg = telegram_is_preset_server(&srv)
			mcpx_server_destroy(&srv)
			ordered_remove(&s.cfg.servers, i)
			break
		}
		if was_tg {
			tg_api_id, tg_api_hash, _ = telegram_server_credentials_locked(s, id, context.temp_allocator)
		}
		mcpx_secret_remove(&s.secrets, id)
		mcpx_refresh_state_clear_locked(s, id)
		save_cfg()
		save_secrets()
		sync.mutex_unlock(&s.mu)
		reset_id = strings.clone(id, context.temp_allocator)
		if was_wa do whatsapp_logout_async(base_dir, id, true)
		if was_tg do telegram_logout_async(base_dir, id, true, tg_api_id, tg_api_hash)

	case "mcpx_settings":
		sync.mutex_lock(&s.mu)
		if v, ok := obj["only_diri"].(json.Boolean); ok do s.cfg.only_diri = v
		if v, ok := obj["compact"].(json.Boolean); ok {
			s.cfg.compact = v
			s.cfg.compact_manual = true
		}
		if v, ok := obj["compact_manual"].(json.Boolean); ok do s.cfg.compact_manual = v
		save_cfg()
		sync.mutex_unlock(&s.mu)

	case "mcpx_signin":
		id := json_obj_str(obj, "id")
		// Ensure the gateway is listening so its callback port is ready, and upgrade remote
		// servers whose auth was "none" to "oauth" when the user explicitly signs in.
		_ = mcpx_gateway_start()
		is_qr := false
		is_tg := false
		sync.mutex_lock(&s.mu)
		if srv := mcpx_find(&s.cfg, id); srv != nil {
			if srv.auth == .Qr {
				is_qr = true
				is_tg = telegram_is_preset_server(srv)
			} else if len(srv.url) > 0 && srv.auth == .None {
				srv.auth = .OAuth
				save_cfg()
			}
		}
		sync.mutex_unlock(&s.mu)
		if is_qr {
			if is_tg do telegram_pair_begin_async(id)
			else do whatsapp_pair_begin_async(id)
		} else {
			mcpx_oauth_begin_async(id)
		}
		return true

	case "mcpx_signin_cancel":
		whatsapp_pair_cancel()
		telegram_pair_cancel()
		return true

	case "mcpx_signin_password":
		id := json_obj_str(obj, "id")
		pwd := json_obj_str(obj, "password")
		_ = telegram_pair_submit_password(id, pwd)
		return true

	case "mcpx_signout":
		id := json_obj_str(obj, "id")
		was_wa := false
		was_tg := false
		base_dir := ""
		tg_api_id := ""
		tg_api_hash := ""
		sync.mutex_lock(&s.mu)
		base_dir = strings.clone(s.dir, context.temp_allocator)
		if srv := mcpx_find(&s.cfg, id); srv != nil {
			was_wa = whatsapp_is_preset_server(srv)
			was_tg = telegram_is_preset_server(srv)
		}
		if was_tg {
			tg_api_id, tg_api_hash, _ = telegram_server_credentials_locked(s, id, context.temp_allocator)
		}
		if sec := mcpx_secret_for(&s.secrets, id); sec != nil do mcpx_token_destroy(&sec.token)
		mcpx_refresh_state_clear_locked(s, id)
		save_secrets()
		sync.mutex_unlock(&s.mu)
		reset_id = strings.clone(id, context.temp_allocator)
		if was_wa do whatsapp_logout_async(base_dir, id, false)
		if was_tg do telegram_logout_async(base_dir, id, false, tg_api_id, tg_api_hash)

	case "mcpx_check": // connect now and count its tools (a thread: the network may be slow)
		mcpx_check_async(json_obj_str(obj, "id"))
		return true

	case "mcpx_import":
		mcpx_import_all(json_obj_str(obj, "cwd"))
		if client_fd >= 0 do daemon_send_line(client_fd, mcpx_imports_event(json_obj_str(obj, "cwd")))

	case "mcpx_import_one":
		name := json_obj_str(obj, "name")
		from := json_obj_str(obj, "from")
		cwd := json_obj_str(obj, "cwd")
		added_id, added_auth, direct_oauth := mcpx_import_one(name, from, cwd)
		if len(added_id) > 0 {
			_ = mcpx_gateway_start()
			if direct_oauth {
				mcpx_oauth_begin_async(added_id)
			} else if added_auth == .OAuth {
				mcpx_connect_or_signin_async(added_id)
			} else {
				mcpx_check_async(added_id)
			}
		}
		if client_fd >= 0 do daemon_send_line(client_fd, mcpx_imports_event(cwd))

	case "mcpx_connect_all":
		cwd := json_obj_str(obj, "cwd")
		if json_obj_bool(obj, "import", false) {
			mcpx_import_all(cwd)
			if client_fd >= 0 do daemon_send_line(client_fd, mcpx_imports_event(cwd))
		}
		_ = mcpx_gateway_start()
		mcpx_connect_all_start()
	case:
		return false
	}
	if len(reset_id) > 0 {
		if up := mcpx_up_find(reset_id); up != nil do mcpx_up_reset(up)
	}
	sync.mutex_lock(&s.mu)
	any := len(s.cfg.servers) > 0
	sync.mutex_unlock(&s.mu)
	if any do _ = mcpx_gateway_start()
	if d.prewarm.active do prewarm_clear(d) // it was started with the old list
	daemon_broadcast_line(d, mcpx_state_event())
	setup_cards_reconcile_mcp(d)
	return true
}

// Daemon loop: what the plugins bring changed. `by_person`: they just did it, so a server that wants a
// sign-in may open the browser now.
mcpx_plugins_apply :: proc(d: ^Daemon, want: []Mcpx_Plugin_Server, off: []string, by_person: bool) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	if !s.loaded do return
	sync.mutex_lock(&s.mu)
	ch := mcpx_plugin_servers_apply(&s.cfg, want, off)
	for id in ch.gone {
		mcpx_secret_remove(&s.secrets, id)
		mcpx_refresh_state_clear_locked(s, id)
	}
	if ch.any do save_cfg()
	if len(ch.gone) > 0 do save_secrets()
	any := len(s.cfg.servers) > 0
	sync.mutex_unlock(&s.mu)
	if !ch.any do return
	for ids in ([2][]string{ch.gone[:], ch.stopped[:]}) do for id in ids do if up := mcpx_up_find(id); up != nil do mcpx_up_reset(up)
	if any do _ = mcpx_gateway_start()
	if by_person do for id in ch.added do mcpx_connect_or_signin_async(id)
	daemon_broadcast_line(d, mcpx_state_event())
	setup_cards_reconcile_mcp(d)
}

// Servers in the agents' own settings that could be brought over (no secrets).
mcpx_imports_event :: proc(cwd := "") -> string {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	list: [dynamic]Mcpx_Import
	defer mcpx_imports_destroy(&list)
	sync.mutex_lock(&s.mu)
	mcpx_scan_imports(os.get_env("HOME", context.temp_allocator), &s.cfg, &list, cwd)
	sync.mutex_unlock(&s.mu)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcpx_imports","servers":[`)
	for m, i in list {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"from":`)
		json_write_str(&sb, m.from)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, m.name)
		if len(m.url) > 0 {
			strings.write_string(&sb, `,"url":`)
			json_write_str(&sb, m.url)
		}
		if len(m.command) > 0 {
			strings.write_string(&sb, `,"command":`)
			json_write_str(&sb, m.command)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
add_import_locked :: proc(s: ^Mcpx_Service, m: ^Mcpx_Import) -> (id: string, auth: Mcpx_Auth, direct_oauth: bool, ok: bool) {
	if len(s.cfg.servers) >= MCPX_SERVERS_MAX do return "", .None, false, false
	n := Mcpx_Server{
		id            = mcpx_new_id(),
		name          = strings.clone(m.name),
		url           = strings.clone(m.url),
		command       = strings.clone(m.command),
		client_id     = strings.clone(m.client_id),
		callback_port = m.callback_port,
		enabled       = true,
	}
	for a in m.args do append(&n.args, strings.clone(a))
	n.auth = len(m.headers) > 0 ? .Headers : (len(m.url) > 0 ? .OAuth : .None)
	if len(n.url) > 0 {
		if p, has := mcpx_preset_by_url(n.url); has {
			n.preset = strings.clone(p.key)
			if len(n.client_id) == 0 && len(p.client_id) > 0 do n.client_id = strings.clone(p.client_id)
			if n.callback_port == 0 && p.callback_port > 0 do n.callback_port = p.callback_port
		}
	}
	n.slug = mcpx_make_slug(&s.cfg, n.name, n.id)
	if len(m.headers) > 0 || len(m.env) > 0 {
		sec := mcpx_secret_for(&s.secrets, n.id, true)
		for e in m.headers {
			append(&sec.headers, Mcpx_Pair{strings.clone(e.key), strings.clone(e.value)})
			append(&n.secret_keys, strings.clone(e.key))
		}
		for e in m.env {
			append(&sec.env, Mcpx_Pair{strings.clone(e.key), strings.clone(e.value)})
			append(&n.secret_keys, strings.clone(e.key))
		}
	}
	id = strings.clone(n.id, context.temp_allocator)
	auth = n.auth
	direct_oauth = n.auth == .OAuth && (len(n.preset) > 0 || len(n.client_id) > 0 || n.callback_port > 0)
	append(&s.cfg.servers, n)
	return id, auth, direct_oauth, true
}

// Copies every importable server in, turned on, with its headers, OAuth client, or environment.
mcpx_import_all :: proc(cwd := "") {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	list: [dynamic]Mcpx_Import
	defer mcpx_imports_destroy(&list)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	mcpx_scan_imports(os.get_env("HOME", context.temp_allocator), &s.cfg, &list, cwd)
	for &m in list {
		if _, _, _, ok := add_import_locked(s, &m); !ok do break
	}
	save_cfg()
	save_secrets()
}

// Imports one discovered server by name (and optional source).
mcpx_import_one :: proc(name, from, cwd: string) -> (id: string, auth: Mcpx_Auth, direct_oauth: bool) {
	context.allocator = runtime.heap_allocator()
	s := &g_mcpx
	list: [dynamic]Mcpx_Import
	defer mcpx_imports_destroy(&list)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	mcpx_scan_imports(os.get_env("HOME", context.temp_allocator), &s.cfg, &list, cwd)
	for &m in list {
		if !strings.equal_fold(m.name, name) do continue
		if len(from) > 0 && m.from != from do continue
		added_id, added_auth, is_direct, ok := add_import_locked(s, &m)
		if !ok do return "", .None, false
		save_cfg()
		save_secrets()
		return added_id, added_auth, is_direct
	}
	return "", .None, false
}

mcpx_clear_unneeded_oauth :: proc(id: string) {
	s := &g_mcpx
	changed := false
	sync.mutex_lock(&s.mu)
	if srv := mcpx_find(&s.cfg, id); srv != nil && len(srv.url) > 0 && srv.auth == .OAuth {
		sec := mcpx_secret_for(&s.secrets, id)
		if sec == nil || len(sec.token.access) == 0 {
			srv.auth = .None
			save_cfg()
			changed = true
		}
	}
	sync.mutex_unlock(&s.mu)
	if changed do mcpx_changed()
}

@(private = "file")
check_thread :: proc(id: string) {
	context = runtime.default_context()
	defer delete(id)
	if up := mcpx_up_for(id); up != nil {
		_, err, _ := mcpx_up_tools(up)
		if err == .None do mcpx_clear_unneeded_oauth(id)
	}
	free_all(context.temp_allocator)
}

mcpx_check_async :: proc(id: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	if len(id) == 0 do return
	cid := strings.clone(id)
	if thread.create_and_start_with_poly_data(cid, check_thread, self_cleanup = true) == nil do delete(cid)
}

// Connects first; if an imported remote server turns out to require OAuth (401), starts sign-in.
@(private = "file")
connect_or_signin_thread :: proc(id: string) {
	context = runtime.default_context()
	defer delete(id)
	if up := mcpx_up_for(id); up != nil {
		_, err, _ := mcpx_up_tools(up)
		if err == .None {
			mcpx_clear_unneeded_oauth(id)
		} else if err == .Sign_In {
			mcpx_oauth_begin_run(id)
		}
	}
	free_all(context.temp_allocator)
}

mcpx_connect_or_signin_async :: proc(id: string) {
	context.allocator = runtime.heap_allocator()
	if len(id) == 0 do return
	cid := strings.clone(id)
	if thread.create_and_start_with_poly_data(cid, connect_or_signin_thread, self_cleanup = true) == nil do delete(cid)
}
