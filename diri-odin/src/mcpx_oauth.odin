package diri

// Signing in to a remote MCP server (docs/mcp-proxy.md), as the MCP authorization spec describes:
//
//   1. Find the authorization server: the 401's WWW-Authenticate resource_metadata, else the
//      server's /.well-known/oauth-protected-resource, else the server's own origin.
//   2. Read its metadata (RFC 8414, then OpenID discovery), else assume /authorize and /token.
//   3. A client: the one set on the server, else one Diri registered there before (kept per
//      authorization server, so a second Slack workspace reuses it), else register now (RFC 7591).
//   4. PKCE (S256) and a state; the app opens the page; the browser comes back to the gateway's
//      /oauth/callback on 127.0.0.1; the code is exchanged; tokens go to mcp-secrets.json.
//   5. A 401 later refreshes once (one refresh at a time); a failed refresh asks for a sign-in.
//
// Two servers with the same URL are two sign-ins: tokens belong to the server's id, not its URL.
// Nothing here is logged.

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "../sysport/posix"

MCPX_FLOW_MAX_MS              :: 15 * 60 * 1000
MCPX_REFRESH_LEAD_S            :: i64(5 * 60)      // proactively refresh when < 5 min remain
MCPX_REFRESH_IDLE_S            :: i64(12 * 60 * 60) // periodically refresh long-idle tokens without expires_at
MCPX_REFRESH_CHECK_INTERVAL_S  :: i64(30)          // daemon loop scan cadence
MCPX_REFRESH_BACKOFF_MIN_S     :: i64(60)          // initial transient-error backoff (1 min)
MCPX_REFRESH_BACKOFF_MAX_S     :: i64(30 * 60)     // capped transient-error backoff (30 min)

Mcpx_Refresh_Outcome :: enum u8 {
	Ok,
	Not_Refreshable,
	Transient_Error,
	Auth_Rejected,
}

Mcpx_Refresh_State :: struct {
	server_id:       string, // heap
	in_flight:       bool,
	fail_count:      int,
	next_attempt_at: i64, // unix seconds; 0 = eligible now
}

Mcpx_Flow :: struct {
	state:          string,
	server_id:      string,
	verifier:       string,
	redirect:       string,
	token_endpoint: string,
	client_id:      string,
	client_secret:  string,
	resource:       string,
	scope:          string,
	started:        i64,
}

Mcpx_Chain_Item :: struct {
	server_id:     string, // heap
	name:          string, // heap
	url:           string, // heap
	callback_port: int,
}

Mcpx_Chain :: struct {
	gen:            u64,
	active:         bool,
	total:          int,
	done:           int,
	skipped:        int,
	in_flight:      int,
	browser_opened: bool,
	queue:          [dynamic]Mcpx_Chain_Item,
}

Mcpx_Callback_Reply :: struct {
	status:       int,
	location:     string, // temp: non-empty on 302
	body:         string, // temp: HTML
	keep_cb_port: int,    // non-zero when the next chained server reuses this fixed callback port
}

mcpx_chain_item_destroy :: proc(it: ^Mcpx_Chain_Item) {
	delete(it.server_id)
	delete(it.name)
	delete(it.url)
	it^ = {}
}

mcpx_chain_destroy :: proc(c: ^Mcpx_Chain) {
	for &it in c.queue do mcpx_chain_item_destroy(&it)
	delete(c.queue)
	c^ = {}
}

mcpx_chain_cancel :: proc() {
	s := &g_mcpx
	sync.mutex_lock(&s.mu)
	s.chain.gen += 1
	s.chain.active = false
	s.chain.total = 0
	s.chain.done = 0
	s.chain.skipped = 0
	s.chain.in_flight = 0
	s.chain.browser_opened = false
	for &it in s.chain.queue do mcpx_chain_item_destroy(&it)
	clear(&s.chain.queue)
	sync.mutex_unlock(&s.mu)
}

mcpx_flow_destroy :: proc(f: ^Mcpx_Flow) {
	delete(f.state)
	delete(f.server_id)
	delete(f.verifier)
	delete(f.redirect)
	delete(f.token_endpoint)
	delete(f.client_id)
	delete(f.client_secret)
	delete(f.resource)
	delete(f.scope)
	f^ = {}
}

@(private = "file")
g_refresh_mu: sync.Mutex

@(private = "file")
b64url :: proc(data: []u8) -> string {
	return base64.encode(data, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
}

mcpx_pkce_challenge :: proc(verifier: string) -> string {
	sum := hash.hash_string(.SHA256, verifier, context.temp_allocator)
	return b64url(sum)
}

@(private = "file")
random_token :: proc(n: int) -> string {
	b := make([]u8, n, context.temp_allocator)
	crypto.rand_bytes(b)
	return b64url(b)
}

// "scheme://host" of a URL.
mcpx_origin :: proc(url: string) -> string {
	i := strings.index(url, "://")
	if i < 0 do return url
	j := strings.index_any(url[i + 3:], "/?#")
	return j < 0 ? url : url[:i + 3 + j]
}

// The path of a URL without its query, "" for "/".
@(private = "file")
url_path :: proc(url: string) -> string {
	o := mcpx_origin(url)
	p := url[len(o):]
	if q := strings.index_any(p, "?#"); q >= 0 do p = p[:q]
	return strings.trim_right(p, "/")
}

// A value from a WWW-Authenticate header: resource_metadata="…", scope="…".
mcpx_www_auth_param :: proc(header, key: string) -> string {
	h := header
	for {
		i := strings.index(h, key)
		if i < 0 do return ""
		rest := h[i + len(key):]
		before := i == 0 ? u8(' ') : h[i - 1]
		if (before == ' ' || before == ',') && strings.has_prefix(strings.trim_left_space(rest), "=") {
			rest = strings.trim_left_space(rest)[1:]
			rest = strings.trim_left_space(rest)
			if strings.has_prefix(rest, `"`) {
				end := strings.index_byte(rest[1:], '"')
				return end < 0 ? rest[1:] : rest[1:end + 1]
			}
			end := strings.index_any(rest, ", ")
			return end < 0 ? rest : rest[:end]
		}
		h = rest
	}
}

@(private = "file")
get_json :: proc(url: string) -> (json.Object, bool) {
	r := mcpx_http("GET", url, {"Accept: application/json"}, "", 20)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 do return nil, false
	v, err := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	return o, err == .None && ok
}

Mcpx_As :: struct {
	issuer, authorize, token, register: string,
	scopes:      string, // what the resource said it needs, space separated
	resource:    string, // RFC 9728 resource identifier from PRM (fallback: server URL)
	offline:     bool,   // it offers offline_access
	auth_method: string, // DCR token_endpoint_auth_method ("none" or "client_secret_post")
}

@(private = "file")
pick_dcr_auth_method :: proc(m: json.Object) -> string {
	arr, ok := m["token_endpoint_auth_methods_supported"].(json.Array)
	if !ok || len(arr) == 0 do return "none"
	has_none, has_post := false, false
	for x in arr {
		if s, is_s := x.(json.String); is_s {
			if s == "none" do has_none = true
			if s == "client_secret_post" do has_post = true
		}
	}
	if has_none do return "none"
	if has_post do return "client_secret_post"
	return "none"
}

@(private = "file")
oauth_err_detail :: proc(body: string) -> string {
	v, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if err != .None do return ""
	o, ok := v.(json.Object)
	if !ok do return ""
	if d := strings.trim_space(json_obj_str(o, "error_description")); len(d) > 0 do return d
	return strings.trim_space(json_obj_str(o, "error"))
}

// Steps 1 and 2. All strings temp.
mcpx_discover :: proc(server_url: string, auth_headers: []string = nil) -> (as: Mcpx_As, ok: bool) {
	origin := mcpx_origin(server_url)
	prm_url := ""
	auth_uri := ""
	as.auth_method = "none"
	{
		// An unauthenticated hello: a protected server answers 401 and says where its metadata is.
		h := make([dynamic]string, 0, 4, context.temp_allocator)
		append(&h, "Content-Type: application/json", "Accept: application/json, text/event-stream")
		r := mcpx_http("POST", server_url, h[:], `{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"` + MCPX_PROTOCOL + `","capabilities":{},"clientInfo":{"name":"Diri","version":"` + MCP_SERVER_VERSION + `"}}}`, 20)
		www := strings.clone(mcpx_header(r.headers, "www-authenticate"), context.temp_allocator)
		st := r.status
		mcpx_http_resp_destroy(&r)
		if len(www) == 0 && (st == 405 || st == 400 || st == 401) {
			r2 := mcpx_http("GET", server_url, {"Accept: text/event-stream, application/json"}, "", 15)
			www = strings.clone(mcpx_header(r2.headers, "www-authenticate"), context.temp_allocator)
			mcpx_http_resp_destroy(&r2)
		}
		prm_url = strings.clone(mcpx_www_auth_param(www, "resource_metadata"), context.temp_allocator)
		as.scopes = strings.clone(mcpx_www_auth_param(www, "scope"), context.temp_allocator)
		auth_uri = strings.clone(mcpx_www_auth_param(www, "authorization_uri"), context.temp_allocator)
	}
	issuer := ""
	tries := make([dynamic]string, 0, 3, context.temp_allocator)
	if len(prm_url) > 0 do append(&tries, prm_url)
	if p := url_path(server_url); len(p) > 0 do append(&tries, strings.concatenate({origin, "/.well-known/oauth-protected-resource", p}, context.temp_allocator))
	append(&tries, strings.concatenate({origin, "/.well-known/oauth-protected-resource"}, context.temp_allocator))
	for u in tries {
		prm, got := get_json(u)
		if !got do continue
		if arr, is_a := prm["authorization_servers"].(json.Array); is_a && len(arr) > 0 {
			if s, is_s := arr[0].(json.String); is_s do issuer = strings.clone(s, context.temp_allocator)
		}
		if res := json_obj_str(prm, "resource"); len(res) > 0 {
			as.resource = strings.clone(res, context.temp_allocator)
		}
		if len(as.scopes) == 0 {
			if sa, is_a := prm["scopes_supported"].(json.Array); is_a {
				parts := make([dynamic]string, 0, len(sa), context.temp_allocator)
				for x in sa do if xs, is_s := x.(json.String); is_s do append(&parts, strings.clone(xs, context.temp_allocator))
				as.scopes = strings.join(parts[:], " ", context.temp_allocator)
			}
		}
		break
	}
	if len(issuer) == 0 do issuer = origin
	issuer = strings.trim_right(issuer, "/")
	as.issuer = issuer
	io := mcpx_origin(issuer)
	ip := url_path(issuer)
	metas := make([dynamic]string, 0, 6, context.temp_allocator)
	if len(auth_uri) > 0 do append(&metas, auth_uri)
	append(&metas, strings.concatenate({io, "/.well-known/oauth-authorization-server", ip}, context.temp_allocator))
	if len(ip) > 0 do append(&metas, strings.concatenate({issuer, "/.well-known/oauth-authorization-server"}, context.temp_allocator))
	append(&metas, strings.concatenate({io, "/.well-known/openid-configuration", ip}, context.temp_allocator))
	if len(ip) > 0 do append(&metas, strings.concatenate({issuer, "/.well-known/openid-configuration"}, context.temp_allocator))
	for u in metas {
		m, got := get_json(u)
		if !got do continue
		as.authorize = strings.clone(json_obj_str(m, "authorization_endpoint"), context.temp_allocator)
		as.token = strings.clone(json_obj_str(m, "token_endpoint"), context.temp_allocator)
		as.register = strings.clone(json_obj_str(m, "registration_endpoint"), context.temp_allocator)
		as.auth_method = pick_dcr_auth_method(m)
		if sa, is_a := m["scopes_supported"].(json.Array); is_a {
			for x in sa do if xs, is_s := x.(json.String); is_s && xs == "offline_access" do as.offline = true
		}
		if len(as.authorize) > 0 && len(as.token) > 0 do return as, true
	}
	// The 2025-03-26 fallback: endpoints at the server's origin.
	as.authorize = strings.concatenate({io, "/authorize"}, context.temp_allocator)
	as.token = strings.concatenate({io, "/token"}, context.temp_allocator)
	as.register = strings.concatenate({io, "/register"}, context.temp_allocator)
	return as, true
}

// `scope` and offline_access, when the provider offers it: some (Ory Hydra) give a refresh token only
// for that, and without one the sign-in ends with its first token. Nothing to add to = the provider's
// own default, which naming one scope would replace.
mcpx_scope_lasting :: proc(scope: string, offered: bool) -> string {
	if !offered || len(strings.trim_space(scope)) == 0 do return scope
	for s in strings.fields(scope, context.temp_allocator) do if s == "offline_access" || s == "offline" do return scope
	return strings.concatenate({scope, " offline_access"}, context.temp_allocator)
}

// A client registered for named scopes may ask for those only, so it is kept apart from others.
mcpx_client_key :: proc(issuer, redirect, scope: string) -> string {
	if len(scope) == 0 do return strings.concatenate({issuer, " ", redirect}, context.temp_allocator)
	return strings.concatenate({issuer, " ", redirect, " ", scope}, context.temp_allocator)
}

// The client Diri registered with this provider before, or a new one. Temp strings.
@(private = "file")
client_for :: proc(s: ^Mcpx_Service, as: Mcpx_As, redirect, scope: string, fixed_port: bool) -> (id, secret, redir: string, ok: bool) {
	// Some providers reject 127.0.0.1 and accept localhost.
	tries := [2]string{redirect, mcpx_redirect_uri_localhost()}
	n := fixed_port ? 1 : 2
	for r in tries[:n] {
		key := mcpx_client_key(as.issuer, r, scope)
		sync.mutex_guard(&s.mu)
		for c in s.secrets.clients do if c.key == key {
			return strings.clone(c.client_id, context.temp_allocator), strings.clone(c.client_secret, context.temp_allocator), r, true
		}
	}
	if len(as.register) == 0 do return
	for r in tries[:n] {
		cid, csec := mcpx_register(as.register, r, as.auth_method, scope) or_continue
		sync.mutex_guard(&s.mu)
		append(&s.secrets.clients, Mcpx_Client{key = strings.clone(mcpx_client_key(as.issuer, r, scope)), client_id = strings.clone(cid), client_secret = strings.clone(csec)})
		_ = mcpx_secrets_save(s.dir, &s.secrets)
		return cid, csec, r, true
	}
	return
}

// Step 3: registers Diri as a client. Temp strings.
mcpx_register :: proc(endpoint, redirect: string, auth_method := "none", scope := "") -> (client_id, client_secret: string, ok: bool) {
	method := len(auth_method) > 0 ? auth_method : "none"
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"client_name":"Diri","redirect_uris":[`)
	json_write_str(&sb, redirect)
	strings.write_string(&sb, `],"grant_types":["authorization_code","refresh_token"],"response_types":["code"],"token_endpoint_auth_method":`)
	json_write_str(&sb, method)
	if len(scope) > 0 {
		strings.write_string(&sb, `,"scope":`)
		json_write_str(&sb, scope)
	}
	strings.write_byte(&sb, '}')
	r := mcpx_http("POST", endpoint, {"Content-Type: application/json", "Accept: application/json"}, strings.to_string(sb), 20)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 && r.status != 201 do return "", "", false
	v, err := json.parse(transmute([]u8)r.body, allocator = context.temp_allocator)
	o, is_o := v.(json.Object)
	if err != .None || !is_o do return "", "", false
	id := json_obj_str(o, "client_id")
	if len(id) == 0 do return "", "", false
	return strings.clone(id, context.temp_allocator), strings.clone(json_obj_str(o, "client_secret"), context.temp_allocator), true
}

mcpx_redirect_uri :: proc() -> string {
	return fmt.tprintf("http://127.0.0.1:%d/oauth/callback", sync.atomic_load(&g_mcpx.gw.port))
}

mcpx_redirect_uri_localhost :: proc() -> string {
	return fmt.tprintf("http://localhost:%d/oauth/callback", sync.atomic_load(&g_mcpx.gw.port))
}

// ── Fixed-port callback listener (for servers with pre-registered callback ports, e.g. Slack) ─

@(private = "file")
Mcpx_Cb_Listener :: struct {
	mu:     sync.Mutex,
	active: bool,
	port:   int,
	lfd:    i32,
	wake_r: i32,
	wake_w: i32,
	gen:    u64,
}

@(private = "file")
g_cb_listener: Mcpx_Cb_Listener

@(private = "file")
Cb_Args :: struct {
	lfd:    i32,
	wake_r: i32,
	wake_w: i32,
	port:   int,
	gen:    u64,
}

mcpx_cb_stop :: proc() {
	sync.mutex_lock(&g_cb_listener.mu)
	was := g_cb_listener.active
	w := g_cb_listener.wake_w
	g_cb_listener.gen += 1
	sync.mutex_unlock(&g_cb_listener.mu)
	if !was do return
	if w > 0 do phone_wake_fd(w)
	for _ in 0 ..< 100 {
		sync.mutex_lock(&g_cb_listener.mu)
		still := g_cb_listener.active
		sync.mutex_unlock(&g_cb_listener.mu)
		if !still do break
		diri_sleep_ms(10)
	}
}

@(private = "file")
cb_send_reply :: proc(fd: i32, status: int, body: string, location := "") {
	reason := status == 200 ? "OK" : (status == 302 ? "Found" : phone_reason(status))
	extra := len(location) > 0 ? fmt.tprintf("Location: %s\r\n", location) : ""
	head := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n%s\r\n", status, reason, len(body), extra)
	_ = phone_send_all(fd, head)
	if len(body) > 0 do _ = phone_send_all(fd, body)
}

@(private = "file")
cb_thread :: proc(a: ^Cb_Args) {
	context = runtime.default_context()
	defer {
		diri_fd_close(a.lfd)
		diri_fd_close(a.wake_r)
		diri_fd_close(a.wake_w)
		sync.mutex_lock(&g_cb_listener.mu)
		if g_cb_listener.lfd == a.lfd {
			g_cb_listener.active = false
			g_cb_listener.port = 0
			g_cb_listener.lfd = -1
			g_cb_listener.wake_r = -1
			g_cb_listener.wake_w = -1
		}
		sync.mutex_unlock(&g_cb_listener.mu)
		free(a)
		free_all(context.temp_allocator)
	}
	deadline := dterm_now_ms() + MCPX_FLOW_MAX_MS
	for {
		free_all(context.temp_allocator)
		left := deadline - dterm_now_ms()
		if left <= 0 do return
		sync.mutex_lock(&g_cb_listener.mu)
		stale := g_cb_listener.gen != a.gen
		sync.mutex_unlock(&g_cb_listener.mu)
		if stale do return
		pfds := [2]posix.pollfd{{fd = posix.FD(a.wake_r), events = {.IN}}, {fd = posix.FD(a.lfd), events = {.IN}}}
		if posix.poll(&pfds[0], 2, i32(min(left, 1000))) <= 0 do continue
		if pfds[0].revents != {} {
			phone_drain_fd(a.wake_r)
			return
		}
		if pfds[1].revents == {} do continue
		ip: u32
		fd := diri_phone_accept(a.lfd, &ip)
		if fd < 0 do continue
		if ip != 0x7F000001 {
			diri_fd_close(fd)
			continue
		}
		// Read HTTP request head.
		buf := make([dynamic]u8, 0, 4096, context.temp_allocator)
		rdead := dterm_now_ms() + 5000
		he := 0
		for dterm_now_ms() < rdead {
			pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
			if posix.poll(&pfd, 1, 200) <= 0 do continue
			tmp: [4096]u8 = ---
			n := posix.recv(posix.FD(fd), &tmp[0], len(tmp), {})
			if n <= 0 do break
			append(&buf, ..tmp[:n])
			he = phone_head_end(buf[:])
			if he > 0 || len(buf) > PHONE_HEAD_MAX do break
		}
		if he == 0 {
			diri_fd_close(fd)
			continue
		}
		r: Phone_Request
		_, ok := phone_parse_head(string(buf[:he]), &r)
		if !ok || r.method != .Get {
			cb_send_reply(fd, 404, "")
			diri_fd_close(fd)
			continue
		}
		is_cb := (r.seg_count == 1 && r.segs[0] == "callback") || (r.seg_count == 2 && r.segs[0] == "oauth" && r.segs[1] == "callback")
		if !is_cb {
			cb_send_reply(fd, 404, "")
			diri_fd_close(fd)
			continue
		}
		code, _ := phone_query(&r, "code")
		state, _ := phone_query(&r, "state")
		oerr, _ := phone_query(&r, "error")
		odesc, _ := phone_query(&r, "error_description")
		rep := mcpx_oauth_finish(state, code, oerr, odesc)
		cb_send_reply(fd, rep.status, rep.body, rep.location)
		diri_fd_close(fd)
		if rep.keep_cb_port == a.port {
			deadline = dterm_now_ms() + MCPX_FLOW_MAX_MS
			continue
		}
		return
	}
}

mcpx_cb_listen :: proc(port: int) -> (ok: bool, err: string) {
	// Reuse an already-active listener on the same port (safe even when called from cb_thread).
	sync.mutex_lock(&g_cb_listener.mu)
	if g_cb_listener.active && g_cb_listener.port == port {
		sync.mutex_unlock(&g_cb_listener.mu)
		return true, ""
	}
	prev_w := g_cb_listener.active ? g_cb_listener.wake_w : -1
	if g_cb_listener.active {
		g_cb_listener.gen += 1
		g_cb_listener.active = false
		g_cb_listener.port = 0
		g_cb_listener.lfd = -1
		g_cb_listener.wake_r = -1
		g_cb_listener.wake_w = -1
	}
	sync.mutex_unlock(&g_cb_listener.mu)
	if prev_w > 0 do phone_wake_fd(prev_w)

	lfd := diri_phone_listen(0x7F000001, i32(port))
	if lfd < 0 {
		return false, fmt.tprintf("Port %d is in use. Close any other sign-in window or CLI login and try again.", port)
	}
	wr, ww := mcpx_pipe()
	if wr < 0 || ww < 0 {
		diri_fd_close(lfd)
		return false, "Diri couldn't start the sign-in listener."
	}
	sync.mutex_lock(&g_cb_listener.mu)
	g_cb_listener.gen += 1
	gen := g_cb_listener.gen
	g_cb_listener.active = true
	g_cb_listener.port = port
	g_cb_listener.lfd = lfd
	g_cb_listener.wake_r = wr
	g_cb_listener.wake_w = ww
	sync.mutex_unlock(&g_cb_listener.mu)
	a := new(Cb_Args, runtime.heap_allocator())
	a^ = {lfd = lfd, wake_r = wr, wake_w = ww, port = port, gen = gen}
	if thread.create_and_start_with_poly_data(a, cb_thread, self_cleanup = true) == nil {
		diri_fd_close(lfd)
		diri_fd_close(wr)
		diri_fd_close(ww)
		free(a, runtime.heap_allocator())
		sync.mutex_lock(&g_cb_listener.mu)
		g_cb_listener.active = false
		g_cb_listener.lfd = -1
		sync.mutex_unlock(&g_cb_listener.mu)
		return false, "Diri couldn't start the sign-in listener."
	}
	return true, ""
}

// Builds the sign-in page's URL and remembers the flow. `err` is said to the person.
mcpx_oauth_begin :: proc(id: string) -> (url: string, err: string) {
	u, _, e := mcpx_oauth_begin_ex(id, true)
	return u, e
}

mcpx_oauth_begin_ex :: proc(id: string, listen_now: bool) -> (url: string, cb_port: int, err: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	srv, ok := mcpx_server_snapshot(id)
	if !ok do return "", 0, "This server is turned off."
	if mcpx_is_local(&srv) do return "", 0, "Local servers don't sign in."

	// Inherit pre-registered OAuth client/port from matching preset (covers already-saved Slack servers).
	client_id, client_secret := srv.client_id, ""
	cb_port = srv.callback_port
	if len(client_id) == 0 || cb_port == 0 {
		pr, has_pr := mcpx_preset(srv.preset)
		if !has_pr do pr, has_pr = mcpx_preset_by_url(srv.url)
		if has_pr {
			if len(client_id) == 0 && len(pr.client_id) > 0 do client_id = pr.client_id
			if cb_port == 0 && pr.callback_port > 0 do cb_port = pr.callback_port
		}
	}

	redirect := ""
	if cb_port > 0 {
		if listen_now {
			cb_ok, cb_err := mcpx_cb_listen(cb_port)
			if !cb_ok do return "", cb_port, cb_err
		}
		redirect = fmt.tprintf("http://localhost:%d/callback", cb_port)
	} else {
		if sync.atomic_load(&s.gw.port) == 0 && !mcpx_gateway_start_from_thread() do return "", 0, "Diri couldn't open a port for the sign-in to come back to."
		redirect = mcpx_redirect_uri()
	}

	as, _ := mcpx_discover(srv.url)
	scope := len(srv.scopes) > 0 ? srv.scopes : as.scopes
	if len(client_id) == 0 { // one given to Diri asks for what it always did: it may not be allowed more
		lasting := mcpx_scope_lasting(scope, as.offline)
		cid, csec, redir: string
		got := false
		if lasting != scope {
			cid, csec, redir, got = client_for(s, as, redirect, lasting, cb_port > 0)
			if got do scope = lasting
		}
		if !got do cid, csec, redir, got = client_for(s, as, redirect, "", cb_port > 0)
		if !got {
			if len(as.register) == 0 do return "", cb_port, fmt.tprintf("%s needs a client ID to sign in.", srv.name)
			return "", cb_port, fmt.tprintf("%s didn't let Diri register for sign-in. It may need a client ID.", srv.name)
		}
		client_id, client_secret, redirect = cid, csec, redir
	}
	verifier := random_token(32)
	state := random_token(16)
	resource := len(as.resource) > 0 ? as.resource : srv.url
	q := mcpx_form(
		"response_type", "code",
		"client_id", client_id,
		"redirect_uri", redirect,
		"code_challenge", mcpx_pkce_challenge(verifier),
		"code_challenge_method", "S256",
		"state", state,
		"scope", scope,
		"resource", resource,
	)
	sep := strings.index_byte(as.authorize, '?') >= 0 ? "&" : "?"
	url = strings.concatenate({as.authorize, sep, q}, context.temp_allocator)

	now := dterm_now_ms()
	sync.mutex_lock(&s.mu)
	for i := len(s.flows) - 1; i >= 0; i -= 1 {
		f := &s.flows[i]
		if f.server_id == id || now - f.started > MCPX_FLOW_MAX_MS { // a newer sign-in replaces an older one
			mcpx_flow_destroy(f)
			ordered_remove(&s.flows, i)
		}
	}
	append(&s.flows, Mcpx_Flow{
		state          = strings.clone(state),
		server_id      = strings.clone(id),
		verifier       = strings.clone(verifier),
		redirect       = strings.clone(redirect),
		token_endpoint = strings.clone(as.token),
		client_id      = strings.clone(client_id),
		client_secret  = strings.clone(client_secret),
		resource       = strings.clone(resource),
		scope          = strings.clone(scope),
		started        = now,
	})
	sync.mutex_unlock(&s.mu)
	return url, cb_port, ""
}

mcpx_oauth_begin_run :: proc(id: string) {
	mcpx_chain_cancel()
	s := &g_mcpx
	up := mcpx_up_for(id)
	mcpx_up_set_status(up, .Connecting)
	url, err := mcpx_oauth_begin(id)
	sync.mutex_lock(&s.mu)
	if len(err) > 0 {
		replace_str(&s.notice, err)
	} else {
		replace_str(&s.open_url, url)
		replace_str(&s.notice, "")
	}
	sync.mutex_unlock(&s.mu)
	if len(err) > 0 {
		mcpx_up_set_status(up, .Sign_In, err)
	} else {
		mcpx_up_set_status(up, .Sign_In, "Finish sign-in in your browser")
	}
	mcpx_changed()
}

// ── Single-tab OAuth chain ("Connect all") ───────────────────────────────────

@(private = "file")
Chain_Worker_Args :: struct {
	id:          string, // heap
	name:        string, // heap
	gen:         u64,
	probe_first: bool,
}

@(private = "file")
chain_pop_ready_item :: proc(gen: u64) -> (it: Mcpx_Chain_Item, ok: bool) {
	s := &g_mcpx
	for {
		sync.mutex_lock(&s.mu)
		if !s.chain.active || (gen != 0 && s.chain.gen != gen) || len(s.chain.queue) == 0 {
			sync.mutex_unlock(&s.mu)
			return {}, false
		}
		cand := s.chain.queue[0]
		ordered_remove(&s.chain.queue, 0)
		sync.mutex_unlock(&s.mu)

		if cand.callback_port > 0 {
			cb_ok, cb_err := mcpx_cb_listen(cand.callback_port)
			if !cb_ok {
				if up := mcpx_up_find(cand.server_id); up != nil do mcpx_up_set_status(up, .Sign_In, cb_err)
				sync.mutex_lock(&s.mu)
				if s.chain.active && (gen == 0 || s.chain.gen == gen) do s.chain.skipped += 1
				sync.mutex_unlock(&s.mu)
				mcpx_chain_item_destroy(&cand)
				continue
			}
		}
		if up := mcpx_up_find(cand.server_id); up != nil do mcpx_up_set_status(up, .Sign_In, "Finish sign-in in your browser")
		return cand, true
	}
}

@(private = "file")
chain_worker_done :: proc(gen: u64) {
	s := &g_mcpx
	sync.mutex_lock(&s.mu)
	if s.chain.gen == gen && s.chain.in_flight > 0 {
		s.chain.in_flight -= 1
		if s.chain.in_flight == 0 && !s.chain.browser_opened {
			s.chain.active = false
		}
	}
	sync.mutex_unlock(&s.mu)
	mcpx_changed()
}

@(private = "file")
chain_worker_thread :: proc(a: ^Chain_Worker_Args) {
	context = runtime.default_context()
	defer {
		delete(a.id)
		delete(a.name)
		free(a)
		free_all(context.temp_allocator)
	}
	s := &g_mcpx
	up := mcpx_up_for(a.id)
	defer chain_worker_done(a.gen)

	// Non-preset remote servers may not require auth at all (e.g. openaiDocs): probe first.
	if a.probe_first {
		_, perr, _ := mcpx_up_tools(up)
		if perr == .None {
			mcpx_clear_unneeded_oauth(a.id)
			return
		}
		if perr != .Sign_In {
			return
		}
	}

	sync.mutex_lock(&s.mu)
	stale := !s.chain.active || s.chain.gen != a.gen
	if !stale do s.chain.total += 1
	sync.mutex_unlock(&s.mu)
	if stale do return

	mcpx_up_set_status(up, .Connecting)
	url, cb_port, err := mcpx_oauth_begin_ex(a.id, false)
	if len(err) > 0 {
		sync.mutex_lock(&s.mu)
		if s.chain.active && s.chain.gen == a.gen do s.chain.skipped += 1
		sync.mutex_unlock(&s.mu)
		mcpx_up_set_status(up, .Sign_In, err)
		return
	}

	// Either open the ONE browser tab right now (if we're first) or queue for instant 302 redirect.
	open_now := false
	sync.mutex_lock(&s.mu)
	if !s.chain.active || s.chain.gen != a.gen {
		sync.mutex_unlock(&s.mu)
		return
	}
	if !s.chain.browser_opened {
		s.chain.browser_opened = true
		open_now = true
	} else {
		append(&s.chain.queue, Mcpx_Chain_Item{
			server_id     = strings.clone(a.id),
			name          = strings.clone(a.name),
			url           = strings.clone(url),
			callback_port = cb_port,
		})
	}
	sync.mutex_unlock(&s.mu)

	if !open_now {
		mcpx_up_set_status(up, .Sign_In, "Queued for sign-in")
		return
	}

	if cb_port > 0 {
		cb_ok, cb_err := mcpx_cb_listen(cb_port)
		if !cb_ok {
			mcpx_up_set_status(up, .Sign_In, cb_err)
			// Try opening another queued item instead so the chain doesn't stall.
			if nxt, has := chain_pop_ready_item(a.gen); has {
				defer mcpx_chain_item_destroy(&nxt)
				sync.mutex_lock(&s.mu)
				replace_str(&s.open_url, nxt.url)
				replace_str(&s.notice, "")
				sync.mutex_unlock(&s.mu)
				mcpx_changed()
			} else {
				sync.mutex_lock(&s.mu)
				if s.chain.active && s.chain.gen == a.gen {
					s.chain.skipped += 1
					s.chain.browser_opened = false
				}
				sync.mutex_unlock(&s.mu)
			}
			return
		}
	}

	sync.mutex_lock(&s.mu)
	replace_str(&s.open_url, url)
	replace_str(&s.notice, "")
	sync.mutex_unlock(&s.mu)
	mcpx_up_set_status(up, .Sign_In, "Finish sign-in in your browser")
	mcpx_changed()
}

// Connects every enabled server that isn't ready yet: local/header/already-signed-in servers run in
// parallel in the background, and remote OAuth servers run parallel discovery into a single-tab chain.
mcpx_connect_all_start :: proc() {
	context.allocator = runtime.heap_allocator()
	s := &g_mcpx
	check_ids := make([dynamic]string, 0, 8, context.temp_allocator)
	Candidate :: struct {
		id:          string,
		name:        string,
		probe_first: bool,
	}
	cands := make([dynamic]Candidate, 0, 8, context.temp_allocator)

	sync.mutex_lock(&s.mu)
	s.chain.gen += 1
	gen := s.chain.gen
	s.chain.active = false
	s.chain.total = 0
	s.chain.done = 0
	s.chain.skipped = 0
	s.chain.in_flight = 0
	s.chain.browser_opened = false
	for &it in s.chain.queue do mcpx_chain_item_destroy(&it)
	clear(&s.chain.queue)

	for &srv in s.cfg.servers {
		if !srv.enabled do continue
		sec := mcpx_secret_for(&s.secrets, srv.id)
		has_token := sec != nil && len(sec.token.access) > 0
		if mcpx_is_local(&srv) || srv.auth == .Headers || (srv.auth == .None && len(srv.url) > 0) || has_token {
			append(&check_ids, strings.clone(srv.id, context.temp_allocator))
			continue
		}
		if len(srv.url) > 0 && srv.auth == .OAuth {
			is_direct := len(srv.preset) > 0 || len(srv.client_id) > 0 || srv.callback_port > 0
			if !is_direct {
				_, is_direct = mcpx_preset_by_url(srv.url)
			}
			append(&cands, Candidate{
				id          = strings.clone(srv.id, context.temp_allocator),
				name        = strings.clone(srv.name, context.temp_allocator),
				probe_first = !is_direct,
			})
		}
	}
	if len(cands) > 0 {
		s.chain.active = true
		s.chain.in_flight = len(cands)
	}
	sync.mutex_unlock(&s.mu)

	for id in check_ids {
		if up := mcpx_up_find(id); up != nil {
			st, _, _ := mcpx_up_status(up)
			if st == .Ready do continue
		}
		mcpx_check_async(id)
	}
	for c in cands {
		a := new(Chain_Worker_Args, runtime.heap_allocator())
		a^ = {
			id          = strings.clone(c.id),
			name        = strings.clone(c.name),
			gen         = gen,
			probe_first = c.probe_first,
		}
		if thread.create_and_start_with_poly_data(a, chain_worker_thread, self_cleanup = true) == nil {
			delete(a.id)
			delete(a.name)
			free(a)
			chain_worker_done(gen)
		}
	}
}

@(private = "file")
chain_advance :: proc(succeeded: bool) -> (nxt: Mcpx_Chain_Item, has_nxt: bool, done_n, total_n, skipped_n: int) {
	s := &g_mcpx
	sync.mutex_lock(&s.mu)
	if !s.chain.active {
		sync.mutex_unlock(&s.mu)
		return {}, false, 0, 0, 0
	}
	gen := s.chain.gen
	if succeeded do s.chain.done += 1
	else do s.chain.skipped += 1
	sync.mutex_unlock(&s.mu)

	// Wait briefly if a parallel discovery worker is still finishing so we don't end the tab early.
	wait_until := dterm_now_ms() + 4000
	for {
		if cand, ok := chain_pop_ready_item(gen); ok {
			sync.mutex_lock(&s.mu)
			done_n, total_n, skipped_n = s.chain.done, s.chain.total, s.chain.skipped
			sync.mutex_unlock(&s.mu)
			return cand, true, done_n, total_n, skipped_n
		}
		sync.mutex_lock(&s.mu)
		still := s.chain.active && s.chain.gen == gen && s.chain.in_flight > 0
		if !still || dterm_now_ms() >= wait_until {
			if s.chain.gen == gen && len(s.chain.queue) == 0 && s.chain.in_flight == 0 {
				s.chain.active = false
			}
			done_n, total_n, skipped_n = s.chain.done, s.chain.total, s.chain.skipped
			sync.mutex_unlock(&s.mu)
			return {}, false, done_n, total_n, skipped_n
		}
		sync.mutex_unlock(&s.mu)
		diri_sleep_ms(25)
	}
}

@(private = "file")
begin_thread :: proc(id: string) {
	context = runtime.default_context()
	defer delete(id)
	mcpx_oauth_begin_run(id)
	free_all(context.temp_allocator)
}

// Daemon loop: discovery talks to the network, so it runs on a thread of its own; the page to open
// comes back through mcpx_daemon_tick.
mcpx_oauth_begin_async :: proc(id: string) {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	if len(id) == 0 do return
	cid := strings.clone(id)
	if thread.create_and_start_with_poly_data(cid, begin_thread, self_cleanup = true) == nil do delete(cid)
}

// From a thread: the gateway may not be listening yet when the first server is a sign-in one.
mcpx_gateway_start_from_thread :: proc() -> bool {
	return sync.atomic_load(&g_mcpx.gw.port) != 0
}

// Pure unix expiry calculation from `expires_in` seconds; <= 0 means unknown (0).
mcpx_compute_expires_at :: proc(now_unix, expires_in: i64) -> i64 {
	if expires_in <= 0 || now_unix <= 0 do return 0
	return now_unix + expires_in
}

// Parses `expires_in` whether the token endpoint returns a JSON number or numeric string.
mcpx_parse_expires_in :: proc(o: json.Object) -> i64 {
	if n := json_obj_i64(o, "expires_in", 0); n > 0 do return n
	if s := strings.trim_space(json_obj_str(o, "expires_in", "")); len(s) > 0 {
		if parsed, ok := strconv.parse_i64(s, 10); ok && parsed > 0 do return parsed
	}
	return 0
}

// Pure exponential backoff in seconds for transient refresh failures (60s, 120s, 240s, ..., capped at 30m).
mcpx_refresh_backoff_s :: proc(fail_count: int) -> i64 {
	if fail_count <= 0 do return 0
	shift := uint(min(fail_count - 1, 5))
	return min(MCPX_REFRESH_BACKOFF_MIN_S << shift, MCPX_REFRESH_BACKOFF_MAX_S)
}

// True when a signed-in OAuth token with a refresh token should be proactively refreshed now.
mcpx_token_needs_proactive_refresh :: proc(t: ^Mcpx_Token, now_unix: i64) -> bool {
	if t == nil || len(t.access) == 0 || len(t.refresh) == 0 || len(t.token_endpoint) == 0 do return false
	if t.expires_at > 0 {
		return t.expires_at - now_unix <= MCPX_REFRESH_LEAD_S
	}
	return t.refreshed_at > 0 && now_unix - t.refreshed_at >= MCPX_REFRESH_IDLE_S
}

// True when a server is not currently refreshing, past any backoff window, and due for proactive refresh.
mcpx_refresh_due :: proc(st: ^Mcpx_Refresh_State, t: ^Mcpx_Token, now_unix: i64) -> bool {
	if st != nil {
		if st.in_flight do return false
		if st.next_attempt_at > 0 && now_unix < st.next_attempt_at do return false
	}
	return mcpx_token_needs_proactive_refresh(t, now_unix)
}

mcpx_refresh_state_for_locked :: proc(s: ^Mcpx_Service, id: string, create := false) -> ^Mcpx_Refresh_State {
	for &rs in s.refresh_states do if rs.server_id == id do return &rs
	if !create do return nil
	append(&s.refresh_states, Mcpx_Refresh_State{server_id = strings.clone(id, runtime.heap_allocator())})
	return &s.refresh_states[len(s.refresh_states) - 1]
}

mcpx_refresh_state_clear_locked :: proc(s: ^Mcpx_Service, id: string) {
	for &rs, i in s.refresh_states do if rs.server_id == id {
		delete(rs.server_id, runtime.heap_allocator())
		ordered_remove(&s.refresh_states, i)
		return
	}
}

@(private = "file")
store_tokens :: proc(id: string, body: string, f: ^Mcpx_Flow = nil, keep_refresh := "") -> bool {
	s := &g_mcpx
	v, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != .None || !ok do return false
	access := json_obj_str(o, "access_token")
	if len(access) == 0 do return false
	now := diri_now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if mcpx_find(&s.cfg, id) == nil do return false // removed while signing in
	sec := mcpx_secret_for(&s.secrets, id, true)
	t := &sec.token
	replace_str(&t.access, access)
	refresh := json_obj_str(o, "refresh_token")
	replace_str(&t.refresh, len(refresh) > 0 ? refresh : keep_refresh)
	exp := mcpx_parse_expires_in(o)
	t.expires_at = mcpx_compute_expires_at(now, exp)
	t.refreshed_at = now
	if sc := json_obj_str(o, "scope"); len(sc) > 0 do replace_str(&t.scope, sc)
	if f != nil {
		replace_str(&t.token_endpoint, f.token_endpoint)
		replace_str(&t.client_id, f.client_id)
		replace_str(&t.client_secret, f.client_secret)
		replace_str(&t.resource, f.resource)
		if len(t.scope) == 0 do replace_str(&t.scope, f.scope)
	}
	mcpx_refresh_state_clear_locked(s, id)
	_ = mcpx_secrets_save(s.dir, &s.secrets)
	return true
}

// The browser came back to /oauth/callback (or /callback on a fixed port). Returns either a 302
// redirect to the next server in an active "Connect all" chain or the completion HTML page.
mcpx_oauth_finish :: proc(state, code, oerr: string, odesc := "") -> Mcpx_Callback_Reply {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	f: Mcpx_Flow
	found := false
	name := ""
	sync.mutex_lock(&s.mu)
	for &x, i in s.flows do if len(state) > 0 && x.state == state {
		f = x
		ordered_remove(&s.flows, i)
		found = true
		break
	}
	if found {
		if srv := mcpx_find(&s.cfg, f.server_id); srv != nil do name = strings.clone(srv.name, context.temp_allocator)
	}
	sync.mutex_unlock(&s.mu)
	if !found do return {status = 200, body = page("This sign-in link has expired", "Start the sign-in again from Diri.")}
	defer mcpx_flow_destroy(&f)
	if len(oerr) > 0 || len(code) == 0 {
		msg := len(odesc) > 0 ? odesc : fmt.tprintf("Sign-in to %s was cancelled.", name)
		if up := mcpx_up_find(f.server_id); up != nil do mcpx_up_set_status(up, .Sign_In, msg)
		notice(msg)
		nxt, has_nxt, _, _, _ := chain_advance(false)
		if has_nxt {
			defer mcpx_chain_item_destroy(&nxt)
			return {
				status       = 200,
				body         = page_continue(fmt.tprintf("Skipped %s", name), msg, nxt.name, nxt.url),
				keep_cb_port = nxt.callback_port,
			}
		}
		return {status = 200, body = page("Sign-in cancelled", "You can close this tab.")}
	}
	body := mcpx_form(
		"grant_type", "authorization_code",
		"code", code,
		"redirect_uri", f.redirect,
		"client_id", f.client_id,
		"client_secret", f.client_secret,
		"code_verifier", f.verifier,
		"resource", f.resource,
	)
	r := mcpx_http("POST", f.token_endpoint, {"Content-Type: application/x-www-form-urlencoded", "Accept: application/json"}, body, 30)
	defer mcpx_http_resp_destroy(&r)
	if r.status != 200 || !store_tokens(f.server_id, r.body, &f) {
		detail := oauth_err_detail(r.body)
		msg := len(detail) > 0 ? fmt.tprintf("%s: %s", name, detail) : fmt.tprintf("%s didn't accept the sign-in. Try again.", name)
		if up := mcpx_up_find(f.server_id); up != nil do mcpx_up_set_status(up, .Sign_In, msg)
		notice(msg)
		nxt, has_nxt, _, _, _ := chain_advance(false)
		if has_nxt {
			defer mcpx_chain_item_destroy(&nxt)
			return {
				status       = 200,
				body         = page_continue(fmt.tprintf("Couldn't sign in to %s", name), len(detail) > 0 ? detail : "You can retry it later in Diri.", nxt.name, nxt.url),
				keep_cb_port = nxt.callback_port,
			}
		}
		return {status = 200, body = page("Sign-in didn't finish", len(detail) > 0 ? detail : "Go back to Diri and try again.")}
	}
	if up := mcpx_up_find(f.server_id); up != nil do mcpx_up_reset(up)
	mcpx_check_async(f.server_id)
	nxt, has_nxt, done_n, total_n, skipped_n := chain_advance(true)
	if has_nxt {
		defer mcpx_chain_item_destroy(&nxt)
		loc := strings.clone(nxt.url, context.temp_allocator)
		return {
			status       = 302,
			location     = loc,
			body         = page_continue(fmt.tprintf("Signed in to %s", name), fmt.tprintf("Opening %s…", nxt.name), nxt.name, loc),
			keep_cb_port = nxt.callback_port,
		}
	}
	if total_n > 1 {
		sub := skipped_n > 0 ? fmt.tprintf("%d skipped. Go back to Diri to retry any that didn't finish.", skipped_n) : "You can close this tab and go back to Diri."
		return {status = 200, body = page(fmt.tprintf("Connected %d of %d servers", done_n, total_n), sub)}
	}
	return {status = 200, body = page(fmt.tprintf("Signed in to %s", name), "You can close this tab and go back to Diri.")}
}

@(private = "file")
notice :: proc(text: string) {
	sync.mutex_lock(&g_mcpx.mu)
	replace_str(&g_mcpx.notice, text)
	sync.mutex_unlock(&g_mcpx.mu)
	mcpx_changed()
}

@(private = "file")
html_escape :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in s {
		switch r {
		case '<': strings.write_string(&sb, "&lt;")
		case '>': strings.write_string(&sb, "&gt;")
		case '&': strings.write_string(&sb, "&amp;")
		case '"': strings.write_string(&sb, "&quot;")
		case:     strings.write_rune(&sb, r)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
page :: proc(title, line: string) -> string {
	return fmt.tprintf(`<!doctype html><meta charset="utf-8"><title>%s</title><body style="font:15px -apple-system,system-ui,sans-serif;margin:20vh auto;max-width:28em;color:#222"><h1 style="font-size:20px;font-weight:600">%s</h1><p>%s</p></body>`, html_escape(title), html_escape(title), html_escape(line))
}

@(private = "file")
page_continue :: proc(title, line, next_name, next_url: string) -> string {
	return fmt.tprintf(
		`<!doctype html><meta charset="utf-8"><title>%s</title><body style="font:15px -apple-system,system-ui,sans-serif;margin:20vh auto;max-width:28em;color:#222"><h1 style="font-size:20px;font-weight:600">%s</h1><p>%s</p><p style="margin-top:20px"><a href="%s" style="display:inline-block;padding:8px 14px;border-radius:8px;background:#111;color:#fff;text-decoration:none;font-weight:500">Continue to %s</a></p></body>`,
		html_escape(title), html_escape(title), html_escape(line), html_escape(next_url), html_escape(next_name),
	)
}

// Step 5. Refreshes an OAuth token via its refresh_token (serialized by g_refresh_mu). Never logs tokens.
mcpx_oauth_refresh_ex :: proc(id: string) -> Mcpx_Refresh_Outcome {
	context.allocator = runtime.heap_allocator() // shared with other threads: one allocator for all of it
	s := &g_mcpx
	sync.mutex_guard(&g_refresh_mu)
	sync.mutex_lock(&s.mu)
	sec := mcpx_secret_for(&s.secrets, id)
	if sec == nil || len(sec.token.refresh) == 0 || len(sec.token.token_endpoint) == 0 {
		sync.mutex_unlock(&s.mu)
		return .Not_Refreshable
	}
	t := mcpx_token_clone(sec.token, context.temp_allocator)
	sync.mutex_unlock(&s.mu)
	if sync.atomic_load(&g_refresh_fresh) == id_hash(id) && dterm_now_ms() - sync.atomic_load(&g_refresh_at) < 10_000 do return .Ok
	body := mcpx_form(
		"grant_type", "refresh_token",
		"refresh_token", t.refresh,
		"client_id", t.client_id,
		"client_secret", t.client_secret,
		"resource", t.resource,
	)
	r := mcpx_http("POST", t.token_endpoint, {"Content-Type: application/x-www-form-urlencoded", "Accept: application/json"}, body, 30)
	defer mcpx_http_resp_destroy(&r)
	if r.status == 200 && store_tokens(id, r.body, nil, t.refresh) {
		sync.atomic_store(&g_refresh_fresh, id_hash(id))
		sync.atomic_store(&g_refresh_at, dterm_now_ms())
		return .Ok
	}
	if r.status >= 400 && r.status < 500 {
		// The refresh token is no good: clear tokens and ask for sign-in again.
		sync.mutex_lock(&s.mu)
		if sec2 := mcpx_secret_for(&s.secrets, id); sec2 != nil {
			replace_str(&sec2.token.access, "")
			replace_str(&sec2.token.refresh, "")
			sec2.token.expires_at = 0
			_ = mcpx_secrets_save(s.dir, &s.secrets)
		}
		sync.mutex_unlock(&s.mu)
		if up := mcpx_up_for(id); up != nil do mcpx_up_set_status(up, .Sign_In, "Sign-in expired.")
		mcpx_changed()
		return .Auth_Rejected
	}
	return .Transient_Error
}

// Step 5. True when there is a fresh token now (refreshed here, or just before by another thread).
mcpx_oauth_refresh :: proc(id: string) -> bool {
	return mcpx_oauth_refresh_ex(id) == .Ok
}

// Updates per-server proactive refresh state & transient backoff after a background attempt.
mcpx_refresh_record_outcome :: proc(id: string, outcome: Mcpx_Refresh_Outcome, now_unix: i64) {
	context.allocator = runtime.heap_allocator()
	s := &g_mcpx
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	switch outcome {
	case .Ok, .Auth_Rejected, .Not_Refreshable:
		mcpx_refresh_state_clear_locked(s, id)
	case .Transient_Error:
		rs := mcpx_refresh_state_for_locked(s, id, true)
		rs.in_flight = false
		rs.fail_count += 1
		rs.next_attempt_at = now_unix + mcpx_refresh_backoff_s(rs.fail_count)
	}
}

// Collects enabled OAuth servers due for proactive background refresh and marks them in-flight.
mcpx_collect_proactive_refreshes :: proc(now_unix: i64, allocator := context.temp_allocator) -> []string {
	context.allocator = runtime.heap_allocator()
	s := &g_mcpx
	out := make([dynamic]string, 0, 4, allocator)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for &srv in s.cfg.servers {
		if !srv.enabled || srv.auth != .OAuth || len(srv.url) == 0 do continue
		sec := mcpx_secret_for(&s.secrets, srv.id)
		if sec == nil do continue
		rs := mcpx_refresh_state_for_locked(s, srv.id, false)
		if !mcpx_refresh_due(rs, &sec.token, now_unix) do continue
		rs = mcpx_refresh_state_for_locked(s, srv.id, true)
		rs.in_flight = true
		append(&out, strings.clone(srv.id, allocator))
	}
	return out[:]
}

@(private = "file")
proactive_refresh_thread :: proc(id: string) {
	context = runtime.default_context()
	defer {
		delete(id)
		free_all(context.temp_allocator)
	}
	outcome := mcpx_oauth_refresh_ex(id)
	mcpx_refresh_record_outcome(id, outcome, diri_now_unix())
}

// Lightweight background check called from the daemon loop (throttled to MCPX_REFRESH_CHECK_INTERVAL_S).
// Zero work when mcpx is not loaded or no servers are due.
mcpx_proactive_refresh_tick :: proc(now_unix: i64 = 0) {
	s := &g_mcpx
	if !s.loaded do return
	now := now_unix > 0 ? now_unix : diri_now_unix()
	if s.last_refresh_scan > 0 && now - s.last_refresh_scan < MCPX_REFRESH_CHECK_INTERVAL_S do return
	s.last_refresh_scan = now
	due := mcpx_collect_proactive_refreshes(now, context.temp_allocator)
	for id in due {
		cid := strings.clone(id, runtime.heap_allocator())
		if thread.create_and_start_with_poly_data(cid, proactive_refresh_thread, self_cleanup = true) == nil {
			delete(cid, runtime.heap_allocator())
			mcpx_refresh_record_outcome(id, .Transient_Error, now)
		}
	}
}

// The server whose token was refreshed in the last few seconds: a second request that got the
// same 401 uses the new token instead of refreshing again.
@(private = "file")
g_refresh_fresh: u64

@(private = "file")
g_refresh_at: i64

@(private = "file")
id_hash :: proc(id: string) -> u64 {
	h: u64 = 1469598103934665603
	for i in 0 ..< len(id) do h = (h ~ u64(id[i])) * 1099511628211
	return h | 1
}

_ :: hex
