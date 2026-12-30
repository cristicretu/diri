package diri

// One connection per configured MCP server, shared by every agent (docs/mcp-proxy.md).
//
// Remote servers speak Streamable HTTP: each request is a POST whose answer is JSON or a short
// event stream; the server may name a session (Mcp-Session-Id), and a 404 for that session means
// it forgot it, so the connection starts again once. A server that refuses the POST and answers a
// GET with an event stream is the older HTTP+SSE kind: a stream that stays open, whose first event
// says where to POST, with every answer arriving on the stream.
//
// Local servers are started on first use (stdio, one line per message) and stopped once nobody has
// used them for MCPX_IDLE_MS. Their tool list is kept until the server says it changed.
//
// Several agents can call at once: requests carry Diri's own ids and wait on a semaphore until
// the answer with that id arrives (stdio and SSE), or read it from their own POST (HTTP).
//
// Requests from a server (elicitation, sampling, roots) are answered without asking anyone yet:
// decline, not supported, none. docs/mcp-proxy.md lists that as follow-up work.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sysport/posix"

MCPX_IDLE_MS      :: 10 * 60 * 1000
MCPX_INIT_MS      :: 30_000
MCPX_LIST_MS      :: 30_000
MCPX_CALL_MS      :: 15 * 60 * 1000
MCPX_PROTOCOL     :: "2025-06-18"
MCPX_LINE_MAX     :: 32 << 20

// Tests lower this so handshake-timeout paths finish quickly.
g_mcpx_init_ms: i64 = MCPX_INIT_MS

Mcpx_Status :: enum u8 {
	Idle,       // not connected yet, or a local server that was stopped
	Connecting,
	Ready,
	Sign_In,    // the server wants a sign-in (or a new one)
	Failed,
}

Mcpx_Kind :: enum u8 {
	Unknown,
	Http,
	Sse,
	Stdio,
}

Mcpx_Wait :: struct {
	id:   i64,
	done: sync.Sema,
	msg:  string, // heap: the whole message, set before `done` is posted
}

Mcpx_Up :: struct {
	id:         string, // heap, the server's
	mu:         sync.Mutex, // everything below
	init_mu:    sync.Mutex, // one handshake at a time
	write_mu:   sync.Mutex, // stdio: one line at a time
	gen:        u64,        // bumps on every reset; a reader of an older generation stops
	kind:       Mcpx_Kind,
	ready:      bool,
	session:    string,
	proto:      string,
	sse_post:   string,
	sse_stop:   bool,
	tools:      string, // the tools array as JSON; "" = ask again
	tool_count: int,
	status:     Mcpx_Status,
	err:        string,
	next_id:    i64,
	pending:    [dynamic]^Mcpx_Wait,
	pid:          int,
	proc_h:       os.Process,
	in_f:         ^os.File, // stdin of a local server; its stdout belongs to the reader thread
	emit_events:  bool,     // local helper was spawned with live event emission enabled
	last_used:    i64,      // ms
	busy:         int,
	last_session: string, // heap: most recent caller session id (for elicitation UI)
}

// ── Messages ─────────────────────────────────────────────────────────────────

mcpx_request_json :: proc(id: i64, method, params: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%d,"method":`, id)
	json_write_str(&sb, method)
	if len(params) > 0 {
		strings.write_string(&sb, `,"params":`)
		strings.write_string(&sb, params)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

mcpx_notify_json :: proc(method: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(`{{"jsonrpc":"2.0","method":"%s"}}`, method, allocator = allocator)
}

// The value of `key` in `obj` written back as JSON ("" when absent). Parse `obj` with
// parse_integers: otherwise -32601 is written back as -32601.0, which strict clients refuse
// (Gemini's drops the whole server over it).
mcpx_raw :: proc(obj: json.Object, key: string, allocator := context.temp_allocator) -> string {
	v, ok := obj[key]
	if !ok do return ""
	data, err := json.marshal(v, allocator = allocator)
	if err != nil do return ""
	return string(data)
}

mcpx_msg_id :: proc(obj: json.Object) -> (id: i64, ok: bool) {
	v, has := obj["id"]
	if !has do return 0, false
	#partial switch n in v {
	case json.Integer: return i64(n), true
	case json.Float:   return i64(n), true
	}
	return 0, false
}

// What Diri answers a server's own request with, until someone can be asked in the window.
mcpx_server_request_reply :: proc(obj: json.Object, allocator := context.temp_allocator) -> string {
	idv := mcpx_raw(obj, "id")
	switch json_obj_str(obj, "method") {
	case "ping":
		return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{}}}}`, idv, allocator = allocator)
	case "roots/list":
		return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{"roots":[]}}}}`, idv, allocator = allocator)
	case "elicitation/create":
		return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{"action":"decline"}}}}`, idv, allocator = allocator)
	}
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":"Diri does not support this request"}}}}`, idv, allocator = allocator)
}

// ── State ────────────────────────────────────────────────────────────────────

@(private = "file")
set_status :: proc(up: ^Mcpx_Up, st: Mcpx_Status, err := "") {
	sync.mutex_lock(&up.mu)
	changed := up.status != st || up.err != err
	up.status = st
	replace_str(&up.err, err)
	sync.mutex_unlock(&up.mu)
	if changed do mcpx_changed()
}

mcpx_up_set_status :: proc(up: ^Mcpx_Up, st: Mcpx_Status, err := "") {
	if up == nil do return
	set_status(up, st, err)
}

mcpx_up_status :: proc(up: ^Mcpx_Up) -> (st: Mcpx_Status, err: string, tools: int) {
	sync.mutex_guard(&up.mu)
	return up.status, strings.clone(up.err, context.temp_allocator), up.tool_count
}

mcpx_up_imessage_emit_events :: proc(up: ^Mcpx_Up) -> bool {
	if up == nil do return false
	sync.mutex_guard(&up.mu)
	return up.emit_events
}

mcpx_up_stdio_emit_events :: proc(up: ^Mcpx_Up) -> (running: bool, emit_events: bool) {
	if up == nil do return false, false
	sync.mutex_guard(&up.mu)
	return up.kind == .Stdio && up.pid > 0, up.emit_events
}

mcpx_up_emit_events :: proc(up: ^Mcpx_Up) -> (emit: bool, busy: bool) {
	if up == nil do return false, false
	sync.mutex_guard(&up.mu)
	return up.emit_events, up.busy > 0
}

// Forgets the connection: the next request starts a new one. A local server is stopped.
mcpx_up_reset :: proc(up: ^Mcpx_Up, keep_status := false) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	sync.mutex_lock(&up.mu)
	up.gen += 1
	up.ready = false
	up.kind = .Unknown
	up.emit_events = false
	replace_str(&up.session, "")
	replace_str(&up.sse_post, "")
	up.sse_stop = true
	replace_str(&up.tools, "")
	replace_str(&up.last_session, "")
	pid, in_f, ph := up.pid, up.in_f, up.proc_h
	up.pid, up.in_f = 0, nil
	fail_pending_locked(up)
	if !keep_status {
		up.status = .Idle
		replace_str(&up.err, "")
	}
	sync.mutex_unlock(&up.mu)
	if in_f != nil {
		sync.mutex_lock(&up.write_mu) // not while a line is half written
		os.close(in_f) // most servers end on EOF
		sync.mutex_unlock(&up.write_mu)
	}
	if pid > 0 {
		if st, _ := os.process_wait(ph, 500 * time.Millisecond); !st.exited {
			diri_proc_kill_group(i32(pid))
			if st2, _ := os.process_wait(ph, 500 * time.Millisecond); !st2.exited {
				when ODIN_OS != .Windows {
					_ = posix.kill(posix.pid_t(-pid), .SIGKILL)
				}
				_ = os.process_kill(ph)
				_, _ = os.process_wait(ph, 2 * time.Second)
			}
		}
	}
	mcpx_elicit_withdraw_upstream(up)
	mcpx_changed()
}

@(private = "file")
fail_pending_locked :: proc(up: ^Mcpx_Up) {
	for w in up.pending do sync.sema_post(&w.done) // msg stays "": the caller sees a dropped connection
	clear(&up.pending)
}

@(private = "file")
add_wait :: proc(up: ^Mcpx_Up, w: ^Mcpx_Wait) {
	sync.mutex_guard(&up.mu)
	up.next_id += 1
	w.id = up.next_id
	append(&up.pending, w)
}

@(private = "file")
drop_wait :: proc(up: ^Mcpx_Up, w: ^Mcpx_Wait) {
	sync.mutex_guard(&up.mu)
	for x, i in up.pending do if x == w {
		unordered_remove(&up.pending, i)
		return
	}
}

// A message from the server (stdio line, SSE event, or one event of a POST's stream). Answers go
// to whoever waits for them; requests are answered; a changed tool list is forgotten.
// Returns true when it was the answer to `want` (POST streams stop reading then).
mcpx_up_incoming :: proc(up: ^Mcpx_Up, msg: string, want: i64 = -1, reply_fn: proc(up: ^Mcpx_Up, line: string) = nil) -> bool {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	v, err := json.parse(transmute([]u8)msg, parse_integers = true, allocator = context.temp_allocator)
	if err != .None do return false
	obj, ok := v.(json.Object)
	if !ok do return false
	method := json_obj_str(obj, "method")
	id, has_id := mcpx_msg_id(obj)
	if len(method) == 0 {
		if !has_id do return false
		if id == want do return true
		sync.mutex_lock(&up.mu)
		for w, i in up.pending do if w.id == id {
			w.msg = strings.clone(msg)
			unordered_remove(&up.pending, i)
			sync.sema_post(&w.done)
			break
		}
		sync.mutex_unlock(&up.mu)
		return false
	}
	if _, is_req := obj["id"]; is_req {
		if reply_fn != nil {
			if method == "elicitation/create" && mcpx_elicit_from_upstream(up, obj, reply_fn) {
				return false
			}
			reply_fn(up, mcpx_server_request_reply(obj))
		}
		return false
	}
	if method == "notifications/tools/list_changed" {
		sync.mutex_lock(&up.mu)
		replace_str(&up.tools, "")
		sync.mutex_unlock(&up.mu)
		mcpx_changed()
	} else if method == "notifications/diri/whatsapp_event" {
		if p := mcpx_raw(obj, "params"); len(p) > 0 do whatsapp_enqueue_incoming_event(up.id, p)
	} else if method == "notifications/diri/imessage_event" {
		if p := mcpx_raw(obj, "params"); len(p) > 0 do imessage_enqueue_incoming_event(up.id, p)
	} else if method == "notifications/diri/telegram_event" {
		if p := mcpx_raw(obj, "params"); len(p) > 0 do telegram_enqueue_incoming_event(up.id, p)
	} else if method == "notifications/diri/obsidian_event" {
		if p := mcpx_raw(obj, "params"); len(p) > 0 do obsidian_enqueue_incoming_event(up.id, p)
	}
	return false
}

// ── Asking ───────────────────────────────────────────────────────────────────

Mcpx_Err :: enum u8 {
	None,
	Sign_In,    // 401 with nothing to refresh, or the refresh failed
	Connect,    // nothing answered, or it closed
	Protocol,   // it answered something that isn't MCP
	Timeout,
	Off,        // no such server, or it is turned off
}

// One request on `up`'s connection, starting it when needed. `resp` is the whole JSON-RPC
// message (heap, the caller deletes it). `params` is JSON or "".
mcpx_up_request :: proc(up: ^Mcpx_Up, method, params: string, timeout_ms: i64 = MCPX_CALL_MS, session := "") -> (resp: string, err: Mcpx_Err, detail: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	sync.mutex_lock(&up.mu)
	up.busy += 1
	up.last_used = dterm_now_ms()
	if len(session) > 0 do replace_str(&up.last_session, session)
	sync.mutex_unlock(&up.mu)
	defer {
		sync.mutex_lock(&up.mu)
		up.busy -= 1
		up.last_used = dterm_now_ms()
		sync.mutex_unlock(&up.mu)
	}
	for attempt in 0 ..< 2 {
		if e, d := mcpx_up_ensure(up); e != .None do return "", e, d
		r, e, d, retry := send(up, method, params, timeout_ms)
		if e == .None do return r, .None, ""
		if !retry || attempt == 1 do return "", e, d
	}
	return "", .Connect, ""
}

// Connects and says hello, unless that is done.
mcpx_up_ensure :: proc(up: ^Mcpx_Up) -> (Mcpx_Err, string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	sync.mutex_guard(&up.init_mu)
	sync.mutex_lock(&up.mu)
	ready := up.ready
	sync.mutex_unlock(&up.mu)
	if ready do return .None, ""
	srv, ok := mcpx_server_snapshot(up.id)
	if !ok do return .Off, "This server was removed or turned off in Diri."
	set_status(up, .Connecting)
	e, d := connect(up, &srv)
	if e != .None {
		// Tear down any stdio child, reader thread or SSE stream started before the handshake failed.
		mcpx_up_reset(up, true)
		set_status(up, e == .Sign_In ? .Sign_In : .Failed, d)
		return e, d
	}
	sync.mutex_lock(&up.mu)
	if up.kind == .Unknown { // it answered hello and went away (or was turned off) before this line
		sync.mutex_unlock(&up.mu)
		d = "The server closed the connection."
		set_status(up, .Failed, d)
		return .Connect, d
	}
	up.ready = true
	up.status = .Ready
	replace_str(&up.err, "")
	sync.mutex_unlock(&up.mu)
	mcpx_changed()
	return .None, ""
}

@(private = "file")
init_params :: proc() -> string {
	return `{"protocolVersion":"` + MCPX_PROTOCOL + `","capabilities":{"roots":{"listChanged":false},"elicitation":{}},"clientInfo":{"name":"Diri","version":"` + MCP_SERVER_VERSION + `"}}`
}

@(private = "file")
connect :: proc(up: ^Mcpx_Up, srv: ^Mcpx_Server) -> (Mcpx_Err, string) {
	sync.mutex_lock(&up.mu)
	has_live := up.pid > 0 || up.in_f != nil
	sync.mutex_unlock(&up.mu)
	if has_live do mcpx_up_reset(up, true)
	sync.mutex_lock(&up.mu)
	up.gen += 1
	up.sse_stop = false
	up.next_id = max(up.next_id, 0)
	sync.mutex_unlock(&up.mu)
	if mcpx_is_local(srv) {
		if e, d := stdio_start(up, srv); e != .None do return e, d
	} else {
		// Streamable HTTP first; an older server refuses that POST and gets the SSE stream.
		kind := strings.has_suffix(strings.trim_right(srv.url, "/"), "/sse") ? Mcpx_Kind.Sse : Mcpx_Kind.Http
		sync.mutex_lock(&up.mu)
		up.kind = kind
		sync.mutex_unlock(&up.mu)
		if kind == .Sse {
			if e, d := sse_start(up, srv); e != .None do return e, d
		}
	}
	init_ms := g_mcpx_init_ms > 0 ? g_mcpx_init_ms : MCPX_INIT_MS
	r, e, d, again := send(up, "initialize", init_params(), init_ms, true)
	if e == .Sign_In && again do r, e, d, _ = send(up, "initialize", init_params(), init_ms, true) // token refreshed
	if e == .Protocol && !mcpx_is_local(srv) && up.kind == .Http {
		sync.mutex_lock(&up.mu)
		up.kind = .Sse
		sync.mutex_unlock(&up.mu)
		if e2, d2 := sse_start(up, srv); e2 != .None do return e, d
		r, e, d, _ = send(up, "initialize", init_params(), init_ms, true)
	}
	if e != .None do return e, d
	defer delete(r)
	v, perr := json.parse(transmute([]u8)r, allocator = context.temp_allocator)
	obj, ok := v.(json.Object)
	if perr != .None || !ok do return .Protocol, "The server's answer to hello wasn't MCP."
	if eo, has_err := obj["error"].(json.Object); has_err do return .Protocol, strings.clone(json_obj_str(eo, "message", "The server refused hello."), context.temp_allocator)
	res, has_res := obj["result"].(json.Object)
	if !has_res do return .Protocol, "The server's answer to hello wasn't MCP."
	sync.mutex_lock(&up.mu)
	replace_str(&up.proto, json_obj_str(res, "protocolVersion", MCPX_PROTOCOL))
	sync.mutex_unlock(&up.mu)
	notify(up, "notifications/initialized")
	return .None, ""
}

// Sends and waits. `retry`: the caller may start the connection again and repeat once (session
// gone, token refreshed, local server died).
@(private = "file")
send :: proc(up: ^Mcpx_Up, method, params: string, timeout_ms: i64, hello := false) -> (resp: string, err: Mcpx_Err, detail: string, retry: bool) {
	sync.mutex_lock(&up.mu)
	kind := up.kind
	sync.mutex_unlock(&up.mu)
	switch kind {
	case .Http:
		return http_send(up, method, params, timeout_ms, hello)
	case .Sse, .Stdio:
		w := new(Mcpx_Wait)
		defer free(w)
		add_wait(up, w)
		line := mcpx_request_json(w.id, method, params)
		ok := kind == .Stdio ? stdio_write(up, line) : sse_post(up, line)
		if !ok {
			drop_wait(up, w)
			mcpx_up_reset(up, true)
			return "", .Connect, "The server closed the connection.", !hello
		}
		if !sync.sema_wait_with_timeout(&w.done, time.Duration(timeout_ms) * time.Millisecond) {
			drop_wait(up, w)
			if sync.sema_wait_with_timeout(&w.done, 0) && len(w.msg) > 0 do return w.msg, .None, "", false // arrived just now
			return "", .Timeout, "The server didn't answer in time.", false
		}
		if len(w.msg) == 0 {
			return "", .Connect, "The server closed the connection.", !hello
		}
		return w.msg, .None, "", false
	case .Unknown:
	}
	return "", .Connect, "Not connected.", true
}

@(private = "file")
notify :: proc(up: ^Mcpx_Up, method: string) {
	sync.mutex_lock(&up.mu)
	kind := up.kind
	sync.mutex_unlock(&up.mu)
	line := mcpx_notify_json(method)
	switch kind {
	case .Http:
		srv, ok := mcpx_server_snapshot(up.id)
		if !ok do return
		r := mcpx_http("POST", srv.url, http_headers(up, &srv), line, 30)
		mcpx_http_resp_destroy(&r)
	case .Sse:   _ = sse_post(up, line)
	case .Stdio: _ = stdio_write(up, line)
	case .Unknown:
	}
}

// ── Streamable HTTP ──────────────────────────────────────────────────────────

@(private = "file")
http_headers :: proc(up: ^Mcpx_Up, srv: ^Mcpx_Server, accept := "application/json, text/event-stream") -> []string {
	h := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&h, "Content-Type: application/json", strings.concatenate({"Accept: ", accept}, context.temp_allocator))
	sync.mutex_lock(&up.mu)
	if len(up.session) > 0 do append(&h, strings.concatenate({"Mcp-Session-Id: ", up.session}, context.temp_allocator))
	if len(up.proto) > 0 do append(&h, strings.concatenate({"MCP-Protocol-Version: ", up.proto}, context.temp_allocator))
	sync.mutex_unlock(&up.mu)
	for a in mcpx_auth_headers(srv) do append(&h, a)
	return h[:]
}

@(private = "file")
Post_Wait :: struct {
	up:   ^Mcpx_Up,
	want: i64,
	msg:  string, // heap
}

@(private = "file")
post_event :: proc(user: rawptr, ev: Mcpx_Sse_Event) -> bool {
	pw := (^Post_Wait)(user)
	if len(ev.data) == 0 do return true
	if mcpx_up_incoming(pw.up, ev.data, pw.want, http_reply) {
		pw.msg = strings.clone(ev.data)
		return false
	}
	return true
}

// The answer to a server's request during a POST stream goes back as a POST of its own.
@(private = "file")
http_reply :: proc(up: ^Mcpx_Up, line: string) {
	srv, ok := mcpx_server_snapshot(up.id)
	if !ok do return
	r := mcpx_http("POST", srv.url, http_headers(up, &srv), line, 30)
	mcpx_http_resp_destroy(&r)
}

@(private = "file")
http_send :: proc(up: ^Mcpx_Up, method, params: string, timeout_ms: i64, hello: bool) -> (resp: string, err: Mcpx_Err, detail: string, retry: bool) {
	srv, ok := mcpx_server_snapshot(up.id)
	if !ok do return "", .Off, "This server was removed or turned off in Diri.", false
	sync.mutex_lock(&up.mu)
	up.next_id += 1
	id := up.next_id
	sync.mutex_unlock(&up.mu)
	if hello {
		sync.mutex_lock(&up.mu)
		replace_str(&up.session, "")
		replace_str(&up.proto, "")
		sync.mutex_unlock(&up.mu)
	}
	line := mcpx_request_json(id, method, params)
	pw := Post_Wait{up = up, want = id}
	r := mcpx_http("POST", srv.url, http_headers(up, &srv), line, int(clamp(timeout_ms / 1000, 10, 3600)), post_event, &pw)
	defer mcpx_http_resp_destroy(&r)
	switch {
	case r.status < 0:
		delete(pw.msg)
		return "", .Connect, fmt.tprintf("Couldn't reach %s.", url_host(srv.url)), false
	case r.status == 401 || r.status == 403 && srv.auth == .OAuth:
		delete(pw.msg)
		if srv.auth == .OAuth && mcpx_oauth_refresh(up.id) do return "", .Sign_In, "", true // oauth: retried with the new token
		return "", .Sign_In, srv.auth == .Headers ? "The server refused the key." : "Sign in again.", false
	case r.status == 404 && !hello:
		delete(pw.msg)
		sync.mutex_lock(&up.mu)
		had := len(up.session) > 0
		sync.mutex_unlock(&up.mu)
		if had {
			mcpx_up_reset(up, true) // the server forgot the session: hello again, then repeat
			return "", .Connect, "The server ended the session.", true
		}
		return "", .Protocol, "The server's address answers 404.", false
	case r.status == 202 && len(pw.msg) == 0 && len(r.body) == 0:
		return "", .Protocol, "The server accepted the request but sent no answer.", false
	case r.status < 200 || r.status >= 300:
		delete(pw.msg)
		return "", .Protocol, fmt.tprintf("The server answered %d.", r.status), false
	}
	if hello {
		if sid := mcpx_header(r.headers, "mcp-session-id"); len(sid) > 0 {
			sync.mutex_lock(&up.mu)
			replace_str(&up.session, sid)
			sync.mutex_unlock(&up.mu)
		}
	}
	if len(pw.msg) > 0 do return pw.msg, .None, "", false
	body := strings.trim_space(r.body)
	if len(body) > 0 && body[0] == '{' {
		// One JSON message (a server may also send a server request first in a stream; not here).
		return strings.clone(body), .None, "", false
	}
	return "", .Protocol, "The server's answer wasn't MCP.", false
}

url_host :: proc(url: string) -> string {
	s := url
	if i := strings.index(s, "://"); i >= 0 do s = s[i + 3:]
	if i := strings.index_any(s, "/?#"); i >= 0 do s = s[:i]
	return s
}

// ── HTTP+SSE (older servers) ─────────────────────────────────────────────────

@(private = "file")
Sse_Reader :: struct {
	up:       ^Mcpx_Up,
	gen:      u64,
	base:     string, // heap
	got_post: sync.Sema,
	refs:     i32, // the starter and the thread; the last one frees it
}

@(private = "file")
sse_release :: proc(rd: ^Sse_Reader) {
	if sync.atomic_sub(&rd.refs, 1) == 1 {
		delete(rd.base)
		free(rd)
	}
}

@(private = "file")
sse_event :: proc(user: rawptr, ev: Mcpx_Sse_Event) -> bool {
	rd := (^Sse_Reader)(user)
	up := rd.up
	sync.mutex_lock(&up.mu)
	stale := up.gen != rd.gen || up.sse_stop
	sync.mutex_unlock(&up.mu)
	if stale do return false
	if ev.event == "endpoint" {
		post := resolve_url(rd.base, strings.trim_space(ev.data))
		sync.mutex_lock(&up.mu)
		replace_str(&up.sse_post, post)
		sync.mutex_unlock(&up.mu)
		sync.sema_post(&rd.got_post)
		return true
	}
	if len(ev.data) > 0 do _ = mcpx_up_incoming(up, ev.data, -1, sse_reply)
	return true
}

@(private = "file")
sse_reply :: proc(up: ^Mcpx_Up, line: string) {_ = sse_post(up, line)}

@(private = "file")
sse_thread :: proc(rd: ^Sse_Reader) {
	context = runtime.default_context()
	defer sse_release(rd)
	up := rd.up
	srv, ok := mcpx_server_snapshot(up.id)
	if !ok {
		sync.sema_post(&rd.got_post)
		return
	}
	h := make([dynamic]string, 0, 6, context.temp_allocator)
	append(&h, "Accept: text/event-stream")
	for a in mcpx_auth_headers(&srv) do append(&h, a)
	r := mcpx_http("GET", srv.url, h[:], "", 600, sse_event, rd, &up.sse_stop)
	status := r.status
	mcpx_http_resp_destroy(&r)
	sync.sema_post(&rd.got_post) // in case it never sent the endpoint
	sync.mutex_lock(&up.mu)
	mine := up.gen == rd.gen
	sync.mutex_unlock(&up.mu)
	if mine {
		mcpx_up_reset(up, true)
		if status == 401 do set_status(up, .Sign_In, "Sign in again.")
	}
	free_all(context.temp_allocator)
}

@(private = "file")
sse_start :: proc(up: ^Mcpx_Up, srv: ^Mcpx_Server) -> (Mcpx_Err, string) {
	rd := new(Sse_Reader)
	rd.up = up
	rd.refs = 2
	rd.base = strings.clone(srv.url)
	sync.mutex_lock(&up.mu)
	rd.gen = up.gen
	up.sse_stop = false
	replace_str(&up.sse_post, "")
	sync.mutex_unlock(&up.mu)
	if thread.create_and_start_with_poly_data(rd, sse_thread, self_cleanup = true) == nil {
		rd.refs = 1
		sse_release(rd)
		return .Connect, "Couldn't start a thread."
	}
	init_ms := g_mcpx_init_ms > 0 ? g_mcpx_init_ms : MCPX_INIT_MS
	got := sync.sema_wait_with_timeout(&rd.got_post, time.Duration(init_ms) * time.Millisecond)
	sse_release(rd)
	if !got do return .Timeout, "The server didn't open its event stream."
	sync.mutex_lock(&up.mu)
	has := len(up.sse_post) > 0
	sync.mutex_unlock(&up.mu)
	if !has do return .Protocol, fmt.tprintf("Couldn't reach %s.", url_host(srv.url))
	return .None, ""
}

@(private = "file")
sse_post :: proc(up: ^Mcpx_Up, line: string) -> bool {
	srv, ok := mcpx_server_snapshot(up.id)
	if !ok do return false
	sync.mutex_lock(&up.mu)
	post := strings.clone(up.sse_post, context.temp_allocator)
	sync.mutex_unlock(&up.mu)
	if len(post) == 0 do return false
	h := make([dynamic]string, 0, 6, context.temp_allocator)
	append(&h, "Content-Type: application/json")
	for a in mcpx_auth_headers(&srv) do append(&h, a)
	r := mcpx_http("POST", post, h[:], line, 30)
	defer mcpx_http_resp_destroy(&r)
	return r.status >= 200 && r.status < 300
}

// `ref` against `base`: absolute, rooted ("/messages?…") or relative.
resolve_url :: proc(base, ref: string, allocator := context.allocator) -> string {
	if strings.has_prefix(ref, "http://") || strings.has_prefix(ref, "https://") do return strings.clone(ref, allocator)
	scheme_end := strings.index(base, "://")
	if scheme_end < 0 do return strings.clone(ref, allocator)
	host_end := strings.index_any(base[scheme_end + 3:], "/?#")
	origin := host_end < 0 ? base : base[:scheme_end + 3 + host_end]
	if strings.has_prefix(ref, "/") do return strings.concatenate({origin, ref}, allocator)
	dir := base
	if q := strings.index_any(dir, "?#"); q >= 0 do dir = dir[:q]
	if s := strings.last_index_byte(dir, '/'); s > scheme_end + 2 do dir = dir[:s + 1]
	else do dir = strings.concatenate({origin, "/"}, context.temp_allocator)
	return strings.concatenate({dir, ref}, allocator)
}

// ── Local servers (stdio) ────────────────────────────────────────────────────

@(private = "file")
Stdio_Reader :: struct {
	up:  ^Mcpx_Up,
	gen: u64,
	out: ^os.File,
}

@(private = "file")
stdio_reply :: proc(up: ^Mcpx_Up, line: string) {_ = stdio_write(up, line)}

@(private = "file")
stdio_thread :: proc(rd: ^Stdio_Reader) {
	context = runtime.default_context()
	defer free(rd)
	buf := make([dynamic]u8, 0, 64 * 1024)
	defer delete(buf)
	chunk: [65536]u8 = ---
	fd := posix.FD(os.fd(rd.out))
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&buf, ..chunk[:n])
		start := 0
		for i in 0 ..< len(buf) {
			if buf[i] != '\n' do continue
			line := strings.trim_space(string(buf[start:i]))
			start = i + 1
			if len(line) > 0 && line[0] == '{' do _ = mcpx_up_incoming(rd.up, line, -1, stdio_reply)
			free_all(context.temp_allocator)
		}
		if start > 0 do remove_range(&buf, 0, start)
		if len(buf) > MCPX_LINE_MAX do clear(&buf) // one line that never ends: drop it
	}
	os.close(rd.out)
	sync.mutex_lock(&rd.up.mu)
	mine := rd.up.gen == rd.gen
	sync.mutex_unlock(&rd.up.mu)
	if mine do mcpx_up_reset(rd.up, true) // it exited: the next request starts it again
}

// Enriched PATH and executable lookup for local stdio servers: a Finder-launched app on macOS
// starts with a minimal PATH (/usr/bin:/bin), missing Homebrew (/opt/homebrew/bin), uvx, npx, etc.
mcpx_stdio_path_and_cmd :: proc(command, home, cur_path: string, allocator := context.temp_allocator) -> (resolved_cmd: string, full_path: string) {
	when ODIN_OS == .Windows {
		return strings.clone(command, allocator), strings.clone(cur_path, allocator)
	}
	dirs := make([dynamic]string, 0, 24, context.temp_allocator)
	add_dir :: proc(dirs: ^[dynamic]string, d: string) {
		if len(d) == 0 do return
		for x in dirs do if x == d do return
		append(dirs, d)
	}
	if len(home) > 0 {
		for rel in ([?]string{".local/bin", ".bun/bin", ".cargo/bin", ".npm-global/bin", ".nvm/current/bin", ".volta/bin", ".asdf/shims", ".local/share/mise/shims"}) {
			add_dir(&dirs, fmt.tprintf("%s/%s", home, rel))
		}
		for root in ([2]string{fmt.tprintf("%s/.local/share/nvm", home), fmt.tprintf("%s/.nvm/versions/node", home)}) {
			if entries, err := os.read_all_directory_by_path(root, context.temp_allocator); err == nil {
				for e in entries do if strings.has_prefix(e.name, "v") do add_dir(&dirs, fmt.tprintf("%s/%s/bin", root, e.name))
			}
		}
	}
	for d in ([?]string{"/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"}) do add_dir(&dirs, d)
	if len(cur_path) > 0 {
		rem := cur_path
		for seg in strings.split_iterator(&rem, PATH_SEP) do add_dir(&dirs, seg)
	}
	full_path = strings.join(dirs[:], PATH_SEP, allocator)
	cmd := path_expand_home(command)
	if strings.index_byte(cmd, '/') >= 0 {
		return strings.clone(cmd, allocator), full_path
	}
	for d in dirs {
		cand := fmt.tprintf("%s/%s", d, cmd)
		fi, err := os.stat(cand, context.temp_allocator)
		if err == nil && fi.type != .Directory && (.Execute_User in fi.mode || .Execute_Group in fi.mode || .Execute_Other in fi.mode) {
			return strings.clone(cand, allocator), full_path
		}
	}
	return strings.clone(cmd, allocator), full_path
}

@(private = "file")
stdio_start :: proc(up: ^Mcpx_Up, srv: ^Mcpx_Server) -> (Mcpx_Err, string) {
	home := os.get_env("HOME", context.temp_allocator)
	cur_path := os.get_env("PATH", context.temp_allocator)
	enriched_path := cur_path
	cmd := make([dynamic]string, 0, len(srv.args) + 4, context.temp_allocator)
	emit_events := false
	if whatsapp_is_preset_server(srv) {
		sync.mutex_lock(&g_mcpx.mu)
		base_dir := strings.clone(g_mcpx.dir, context.temp_allocator)
		sync.mutex_unlock(&g_mcpx.mu)
		if !whatsapp_is_paired(base_dir, srv.id) {
			return .Sign_In, "Scan the QR code in Settings > MCP servers."
		}
		bin, ok := whatsapp_helper_path(context.temp_allocator)
		if !ok do return .Connect, "WhatsApp helper binary is not installed in this build."
		emit_events = true
		append(&cmd, bin, "mcp", "--data-dir", whatsapp_data_dir(base_dir, srv.id, context.temp_allocator), "--events")
	} else if imessage_is_preset_server(srv) {
		bin, ok := imessage_helper_path(context.temp_allocator)
		if !ok do return .Connect, "iMessage helper binary is not installed in this build."
		append(&cmd, bin, "mcp")
		emit_events = imessage_has_active_events()
		if emit_events do append(&cmd, "--emit-events")
	} else if telegram_is_preset_server(srv) {
		sync.mutex_lock(&g_mcpx.mu)
		base_dir := strings.clone(g_mcpx.dir, context.temp_allocator)
		sync.mutex_unlock(&g_mcpx.mu)
		if !telegram_is_paired(base_dir, srv.id) {
			return .Sign_In, "Scan the QR code in Settings > MCP servers."
		}
		bin, ok := telegram_helper_path(context.temp_allocator)
		if !ok do return .Connect, "Telegram helper binary is not installed in this build."
		emit_events = telegram_has_active_events()
		append(&cmd, bin, "mcp", "--data-dir", telegram_data_dir(base_dir, srv.id, context.temp_allocator))
		if emit_events do append(&cmd, "--emit-events")
	} else if obsidian_is_preset_server(srv) {
		vault := obsidian_vault_path_from_args(srv.args[:], context.temp_allocator)
		if len(vault) == 0 || !obsidian_vault_valid(vault) {
			return .Connect, "Choose an Obsidian vault folder in Settings > MCP servers."
		}
		bin, ok := obsidian_helper_path(context.temp_allocator)
		if !ok do return .Connect, "Obsidian helper binary is not installed in this build."
		emit_events = obsidian_has_active_events()
		append(&cmd, bin, "mcp", "--vault", vault)
		if emit_events do append(&cmd, "--emit-events")
	} else {
		resolved_cmd: string
		resolved_cmd, enriched_path = mcpx_stdio_path_and_cmd(srv.command, home, cur_path)
		append(&cmd, resolved_cmd)
		for a in srv.args do append(&cmd, a)
	}
	in_r, in_w, e1 := os.pipe()
	if e1 != nil do return .Connect, "Couldn't start the server."
	out_r, out_w, e2 := os.pipe()
	if e2 != nil {
		os.close(in_r)
		os.close(in_w)
		return .Connect, "Couldn't start the server."
	}
	env, _ := os.environ(context.temp_allocator)
	full := make([dynamic]string, 0, len(env) + 8, context.temp_allocator)
	extra := mcpx_server_env(srv.id)
	extra_has_path := false
	for x in extra do if x.key == "PATH" do extra_has_path = true
	is_tg := telegram_is_preset_server(srv)
	for e in env {
		skip := false
		if !extra_has_path && strings.has_prefix(e, "PATH=") do skip = true
		if is_tg && (strings.has_prefix(e, "DIRI_TELEGRAM_API_ID=") || strings.has_prefix(e, "DIRI_TELEGRAM_API_HASH=")) do skip = true
		for x in extra do if strings.has_prefix(e, x.key) && len(e) > len(x.key) && e[len(x.key)] == '=' do skip = true
		// Diri's own: a server started for everyone isn't any one session's.
		for k in ([]string{"DIRI_SESSION_ID", "DIRIJOR_SESSION_ID", "DIRI_MCP_TOKEN"}) do if strings.has_prefix(e, k) && len(e) > len(k) && e[len(k)] == '=' do skip = true
		if !skip do append(&full, e)
	}
	if !extra_has_path && len(enriched_path) > 0 do append(&full, fmt.tprintf("PATH=%s", enriched_path))
	for x in extra do append(&full, fmt.tprintf("%s=%s", x.key, x.value))
	if is_tg {
		if api_id, api_hash, has_creds := telegram_server_credentials(srv.id, context.temp_allocator); has_creds {
			append(&full, fmt.tprintf("DIRI_TELEGRAM_API_ID=%s", api_id))
			append(&full, fmt.tprintf("DIRI_TELEGRAM_API_HASH=%s", api_hash))
		}
	}
	p, err := proc_start(os.Process_Desc{command = cmd[:], env = full[:], stdin = in_r, stdout = out_w, working_dir = home}, own_group = true)
	os.close(in_r)
	os.close(out_w)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		return .Connect, fmt.tprintf("Couldn't start %s.", srv.command)
	}
	sync.mutex_lock(&up.mu)
	up.kind = .Stdio
	up.pid = p.pid
	up.proc_h = p
	up.in_f = in_w
	up.emit_events = emit_events
	gen := up.gen
	sync.mutex_unlock(&up.mu)
	rd := new(Stdio_Reader)
	rd^ = {up = up, gen = gen, out = out_r}
	if thread.create_and_start_with_poly_data(rd, stdio_thread, self_cleanup = true) == nil {
		os.close(out_r)
		free(rd)
		mcpx_up_reset(up, true)
		return .Connect, "Couldn't start a thread."
	}
	return .None, ""
}

@(private = "file")
stdio_write :: proc(up: ^Mcpx_Up, line: string) -> bool {
	sync.mutex_guard(&up.write_mu)
	sync.mutex_lock(&up.mu)
	f := up.in_f
	sync.mutex_unlock(&up.mu)
	if f == nil do return false
	fd := posix.FD(os.fd(f))
	data := strings.concatenate({line, "\n"}, context.temp_allocator)
	n := 0
	for n < len(data) {
		w := posix.write(fd, raw_data(data[n:]), uint(len(data)) - uint(n))
		if w < 0 && posix.errno() == .EINTR do continue
		if w <= 0 do return false
		n += int(w)
	}
	return true
}

// Stops local servers nobody used for MCPX_IDLE_MS. Returns ms until the next one is due (-1: none).
mcpx_up_stop_idle :: proc(up: ^Mcpx_Up, now: i64) -> i64 {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	sync.mutex_lock(&up.mu)
	local := up.kind == .Stdio && up.pid > 0
	due := up.last_used + MCPX_IDLE_MS - now
	busy := up.busy > 0
	sync.mutex_unlock(&up.mu)
	if !local || busy do return local ? MCPX_IDLE_MS : -1
	if whatsapp_has_active_events() {
		if srv, ok := mcpx_server_snapshot(up.id); ok && whatsapp_is_preset_server(&srv) do return MCPX_IDLE_MS
	}
	if imessage_has_active_events() {
		if srv, ok := mcpx_server_snapshot(up.id); ok && imessage_is_preset_server(&srv) do return MCPX_IDLE_MS
	}
	if telegram_has_active_events() {
		if srv, ok := mcpx_server_snapshot(up.id); ok && telegram_is_preset_server(&srv) do return MCPX_IDLE_MS
	}
	if obsidian_has_active_events() {
		if srv, ok := mcpx_server_snapshot(up.id); ok && obsidian_is_preset_server(&srv) do return MCPX_IDLE_MS
	}
	if due > 0 do return due
	mcpx_up_reset(up)
	return -1
}

// ── Tools ────────────────────────────────────────────────────────────────────

// The server's tools as a JSON array (temp), asked once and kept until it says they changed.
mcpx_up_tools :: proc(up: ^Mcpx_Up) -> (tools: string, err: Mcpx_Err, detail: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	sync.mutex_lock(&up.mu)
	if len(up.tools) > 0 && up.ready {
		t := strings.clone(up.tools, context.temp_allocator)
		sync.mutex_unlock(&up.mu)
		return t, .None, ""
	}
	sync.mutex_unlock(&up.mu)
	all := strings.builder_make(context.temp_allocator)
	strings.write_byte(&all, '[')
	count := 0
	cursor := ""
	for page in 0 ..< 20 {
		params := len(cursor) > 0 ? fmt.tprintf(`{{"cursor":%s}}`, cursor) : ""
		r, e, d := mcpx_up_request(up, "tools/list", params, MCPX_LIST_MS)
		if e != .None do return "", e, d
		defer delete(r)
		v, perr := json.parse(transmute([]u8)r, parse_integers = true, allocator = context.temp_allocator)
		obj, ok := v.(json.Object)
		if perr != .None || !ok do return "", .Protocol, "The server's tool list wasn't MCP."
		if eo, is_err := obj["error"].(json.Object); is_err {
			msg := strings.clone(json_obj_str(eo, "message", "The server refused to list its tools."), context.temp_allocator)
			set_status(up, .Failed, msg)
			return "", .Protocol, msg
		}
		res, has_res := obj["result"].(json.Object)
		if !has_res do return "", .Protocol, "The server's tool list wasn't MCP."
		if arr, is_a := res["tools"].(json.Array); is_a {
			for t in arr {
				sanitized: json.Value = t
				if to, is_o := t.(json.Object); is_o {
					sanitized = mcpx_sanitize_tool_object(to, context.temp_allocator)
				}
				data, merr := json.marshal(sanitized, allocator = context.temp_allocator)
				if merr != nil do continue
				if count > 0 do strings.write_byte(&all, ',')
				strings.write_string(&all, string(data))
				count += 1
			}
		}
		next := mcpx_raw(res, "nextCursor")
		if len(next) == 0 || next == "null" || next == cursor || page == 19 do break
		cursor = next
	}
	strings.write_byte(&all, ']')
	out := strings.to_string(all)
	sync.mutex_lock(&up.mu)
	replace_str(&up.tools, out)
	changed := up.tool_count != count
	up.tool_count = count
	sync.mutex_unlock(&up.mu)
	if changed {
		mcpx_record_server_tools(up.id, count)
		mcpx_changed()
	}
	return out, .None, ""
}
