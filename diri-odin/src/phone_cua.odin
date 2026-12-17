package diri

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import "../sysport/posix"

// Mac-to-iPhone discovery & signed WebSocket proxy bridge for live CUA window streams.
// Speaks newline-delimited JSON-RPC 2.0 to `~/.diri-odin/reflex.sock`
// via `reflex_rpc_call` (gracefully returns empty/503 when unavailable) and proxies
// `GET /api/cua/stream/{stream_id}/ws` over the authenticated `:7380` phone gateway
// to the stream's local loopback WebSocket server (`127.0.0.1:<port>`).

PHONE_CUA_STREAM_IDLE_MS       :: 30 * 60_000
PHONE_CUA_UPSTREAM_HANDSHAKE_MS :: 4_000
PHONE_CUA_UPSTREAM_HEAD_MAX    :: 16 * 1024
PHONE_CUA_VIEW_MAX             :: 512 * 1024

// Optional test override for the Reflex Unix socket path; empty uses `~/.diri-odin/reflex.sock`.
g_phone_cua_reflex_sock: string

Phone_Cua_Stream_Target :: struct {
	port:  int,
	token: string,
}

// Strict validation: `[a-zA-Z0-9_-]{1,64}`.
phone_cua_stream_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 do return false
	for i in 0 ..< len(id) {
		ch := id[i]
		ok := (ch >= 'a' && ch <= 'z') ||
		      (ch >= 'A' && ch <= 'Z') ||
		      (ch >= '0' && ch <= '9') ||
		      ch == '_' || ch == '-'
		if !ok do return false
	}
	return true
}

@(private = "file")
phone_cua_header_token_safe :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 256 do return false
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch <= ' ' || ch > '~' do return false
	}
	return true
}

phone_cua_proxy_ws_path :: proc(stream_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("/api/cua/stream/%s/ws", stream_id, allocator = allocator)
}

@(private = "file")
phone_cua_inject_proxy_ws_path :: proc(o: ^json.Object) {
	sid_v, has := o["stream_id"].(json.String)
	if !has do return
	sid := string(sid_v)
	if !phone_cua_stream_id_valid(sid) do return
	o["proxy_ws_path"] = json.String(phone_cua_proxy_ws_path(sid, context.temp_allocator))
}

phone_cua_unwrap_streams_json :: proc(rpc_resp: string, allocator := context.temp_allocator) -> string {
	if len(rpc_resp) == 0 do return `{"streams":[]}`
	val, err := json.parse(transmute([]u8)rpc_resp, allocator = context.temp_allocator)
	if err != .None do return `{"streams":[]}`
	root, ok := val.(json.Object)
	if !ok do return `{"streams":[]}`
	res_obj, rok := root["result"].(json.Object)
	if !rok do return `{"streams":[]}`
	streams_val, sok := res_obj["streams"]
	if !sok do return `{"streams":[]}`
	arr, is_arr := streams_val.(json.Array)
	if !is_arr do return `{"streams":[]}`

	for &elem in arr {
		if o, is_o := &elem.(json.Object); is_o {
			phone_cua_inject_proxy_ws_path(o)
		}
	}

	marshaled, merr := json.marshal(streams_val, allocator = context.temp_allocator)
	if merr != nil do return `{"streams":[]}`
	return fmt.aprintf(`{{"streams":%s}}`, string(marshaled), allocator = allocator)
}

phone_cua_build_start_params :: proc(o: json.Object, allocator := context.temp_allocator) -> (params: string, ok: bool) {
	wid := phone_cua_int(o, "window_id", 0)
	if wid <= 0 do wid = phone_cua_int(o, "wid", 0)
	if wid <= 0 do return "", false

	max_fps := clamp(phone_cua_int(o, "max_fps", 30), 1, 60)
	max_width := clamp(phone_cua_int(o, "max_width", 1280), 320, 3840)
	bitrate := clamp(phone_cua_int(o, "bitrate_kbps", 2500), 250, 20000)

	bind := "lan"
	if bv, has := o["bind"].(json.String); has {
		trimmed := strings.trim_space(string(bv))
		if trimmed == "local" || trimmed == "lan" {
			bind = trimmed
		}
	}

	interactive := true
	if iv, has := o["interactive"].(json.Boolean); has {
		interactive = bool(iv)
	}

	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"window_id":%d,"max_fps":%d,"max_width":%d,"bitrate_kbps":%d,"bind":`, wid, max_fps, max_width, bitrate)
	phone_json_str(&sb, bind)
	fmt.sbprintf(&sb, `,"interactive":%s}}`, interactive ? "true" : "false")
	return strings.to_string(sb), true
}

@(private = "file")
phone_cua_int :: proc(o: json.Object, key: string, fallback: int) -> int {
	v, has := o[key]
	if !has do return fallback
	#partial switch n in v {
	case json.Integer: return int(n)
	case json.Float:   return int(n)
	}
	return fallback
}

@(private = "file")
phone_cua_extract_url_token :: proc(raw_url: string) -> string {
	q := strings.index_byte(raw_url, '?')
	if q < 0 || q + 1 >= len(raw_url) do return ""
	query := raw_url[q + 1:]
	if frag := strings.index_byte(query, '#'); frag >= 0 do query = query[:frag]
	rest := query
	for pair in strings.split_iterator(&rest, "&") {
		if strings.has_prefix(pair, "token=") {
			tok := pair[len("token="):]
			if phone_cua_header_token_safe(tok) do return tok
		}
	}
	return ""
}

// Resolves a stream's loopback port & internal Reflex token from a `reflex.stream_status` JSON-RPC reply.
phone_cua_find_stream_in_rpc :: proc(
	rpc_resp: string,
	stream_id: string,
	allocator := context.temp_allocator,
) -> (target: Phone_Cua_Stream_Target, ok: bool) {
	if len(rpc_resp) == 0 || !phone_cua_stream_id_valid(stream_id) do return {}, false
	val, err := json.parse(transmute([]u8)rpc_resp, allocator = context.temp_allocator)
	if err != .None do return {}, false
	root, rok := val.(json.Object)
	if !rok do return {}, false
	res_obj, res_ok := root["result"].(json.Object)
	if !res_ok do return {}, false

	match: json.Object
	found := false
	if sv, has_s := res_obj["streams"]; has_s {
		if arr, is_arr := sv.(json.Array); is_arr {
			for item in arr {
				o, is_o := item.(json.Object)
				if !is_o do continue
				if sid, has_id := o["stream_id"].(json.String); has_id && string(sid) == stream_id {
					match = o
					found = true
					break
				}
			}
		}
	}
	if !found {
		if sid, has_id := res_obj["stream_id"].(json.String); has_id && string(sid) == stream_id {
			match = res_obj
			found = true
		}
	}
	if !found do return {}, false

	port := phone_cua_int(match, "port", 0)
	if port <= 0 || port > 65535 do return {}, false

	tok := ""
	if tv, has_t := match["token"].(json.String); has_t {
		trimmed := strings.trim_space(string(tv))
		if phone_cua_header_token_safe(trimmed) do tok = trimmed
	}
	if len(tok) == 0 {
		for key in ([4]string{"ws_url", "url", "tailscale_url", "lan_url"}) {
			if uv, has_u := match[key].(json.String); has_u {
				tok = phone_cua_extract_url_token(string(uv))
				if len(tok) > 0 do break
			}
		}
	}

	return Phone_Cua_Stream_Target{
		port  = port,
		token = len(tok) > 0 ? strings.clone(tok, allocator) : "",
	}, true
}

@(private = "file")
phone_cua_resolve_stream :: proc(
	stream_id: string,
	allocator := context.temp_allocator,
) -> (target: Phone_Cua_Stream_Target, ok: bool) {
	if !phone_cua_stream_id_valid(stream_id) do return {}, false
	resp, called := reflex_rpc_call("reflex.stream_status", "{}", g_phone_cua_reflex_sock, context.temp_allocator)
	if !called || len(resp) == 0 do return {}, false
	return phone_cua_find_stream_in_rpc(resp, stream_id, allocator)
}

phone_cua_streams :: proc(res: ^Phone_Response) {
	resp, ok := reflex_rpc_call("reflex.stream_status", "{}", g_phone_cua_reflex_sock, context.temp_allocator)
	if !ok {
		phone_ok(res, `{"streams":[]}`)
		return
	}
	phone_ok(res, phone_cua_unwrap_streams_json(resp, context.temp_allocator))
}

phone_cua_stream_start :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	params, valid := phone_cua_build_start_params(o, context.temp_allocator)
	if !valid {
		phone_error(res, 400, "missing window_id")
		return
	}
	resp, called := reflex_rpc_call("reflex.stream_start", params, g_phone_cua_reflex_sock, context.temp_allocator)
	if !called || len(resp) == 0 {
		phone_error(res, 503, "live window streaming is unavailable on this Mac")
		return
	}
	val, perr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	if perr != .None {
		phone_error(res, 502, "invalid response from stream server")
		return
	}
	root, is_root := val.(json.Object)
	if !is_root {
		phone_error(res, 502, "invalid response from stream server")
		return
	}
	result_obj, has_res := root["result"].(json.Object)
	if !has_res {
		phone_error(res, 503, "stream start failed")
		return
	}
	if ok_flag, has_ok := result_obj["ok"].(json.Boolean); has_ok && !bool(ok_flag) {
		msg := "stream start failed"
		if err_s, has_e := result_obj["error"].(json.String); has_e && len(err_s) > 0 {
			msg = string(err_s)
		}
		phone_error(res, 503, msg)
		return
	}
	phone_cua_inject_proxy_ws_path(&result_obj)
	marshaled, merr := json.marshal(result_obj, allocator = context.temp_allocator)
	if merr != nil {
		phone_error(res, 502, "could not encode stream info")
		return
	}
	phone_ok(res, string(marshaled))
}

// ── Signed WebSocket Stream Proxy (`GET /api/cua/stream/{stream_id}/ws`) ─────

phone_cua_stream_ws :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, stream_id: string) {
	if !phone_cua_stream_id_valid(stream_id) {
		phone_error(res, 400, "invalid stream_id")
		return
	}
	upgrade := strings.to_lower(phone_header(r, "upgrade"), context.temp_allocator)
	ws_key := strings.trim_space(phone_header(r, "sec-websocket-key"))
	if !strings.contains(upgrade, "websocket") || !phone_cua_header_token_safe(ws_key) {
		phone_error(res, 400, "this route needs a WebSocket upgrade")
		return
	}
	target, found := phone_cua_resolve_stream(stream_id, context.temp_allocator)
	if !found {
		phone_error(res, 404, "live stream not found")
		return
	}

	mode_jpeg := false
	if m, has := phone_query(r, "mode"); has && strings.equal_fold(strings.trim_space(m), "jpeg") {
		mode_jpeg = true
	}

	phone_cua_stream_ws_proxy(c, r, res, target.port, target.token, ws_key, mode_jpeg)
}

// Connects to the loopback Reflex stream server, performs the WebSocket HTTP Upgrade handshake,
// forwards the upstream `101 Switching Protocols` response (plus any immediately pipelined
// server frames), and runs a clean bidirectional TCP splice until either side disconnects,
// auth is revoked, or the gateway stops.
phone_cua_stream_ws_proxy :: proc(
	c: ^Phone_Conn,
	r: ^Phone_Request,
	res: ^Phone_Response,
	port: int,
	reflex_token: string,
	ws_key: string,
	mode_jpeg: bool,
) {
	up, dial_err := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = port})
	if dial_err != nil {
		phone_error(res, 502, "live stream upstream is unavailable")
		return
	}
	ufd := i32(up)
	defer net.close(up)
	_ = net.set_option(up, .Send_Timeout, time.Millisecond * PHONE_SEND_MS)
	_ = net.set_option(up, .TCP_Nodelay, true)

	ws_path: string
	if len(reflex_token) > 0 && mode_jpeg {
		ws_path = fmt.tprintf("/ws?token=%s&mode=jpeg", reflex_token)
	} else if len(reflex_token) > 0 {
		ws_path = fmt.tprintf("/ws?token=%s", reflex_token)
	} else if mode_jpeg {
		ws_path = "/ws?mode=jpeg"
	} else {
		ws_path = "/ws"
	}

	up_req := fmt.tprintf(
		"GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: %s\r\n\r\n",
		ws_path, port, ws_key,
	)
	if !phone_send_all(ufd, up_req) {
		phone_error(res, 502, "could not send upstream WebSocket upgrade")
		return
	}

	// Read upstream HTTP/1.1 101 response headers (may also contain initial WS frames right after `\r\n\r\n`).
	up_buf := make([dynamic]u8, 0, 4096)
	defer delete(up_buf)
	deadline := dterm_now_ms() + PHONE_CUA_UPSTREAM_HANDSHAKE_MS
	he := 0
	for {
		he = phone_head_end(up_buf[:])
		if he > 0 || len(up_buf) >= PHONE_CUA_UPSTREAM_HEAD_MAX do break
		left := deadline - dterm_now_ms()
		if left <= 0 || sync.atomic_load(&g_phone.stopping) do break
		pfd := posix.pollfd{fd = posix.FD(ufd), events = {.IN}}
		got := posix.poll(&pfd, 1, i32(min(left, 250)))
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 do continue
		chunk: [4096]u8 = ---
		n := posix.recv(posix.FD(ufd), &chunk[0], len(chunk), {})
		if n > 0 {
			append(&up_buf, ..chunk[:n])
		} else if n < 0 && posix.errno() == .EINTR {
			continue
		} else {
			break
		}
	}

	if he <= 0 || !phone_cua_is_101_head(string(up_buf[:he])) {
		phone_error(res, 502, "live stream upstream did not upgrade to WebSocket")
		return
	}

	res.stream = true
	if !phone_send_all(c.fd, string(up_buf[:])) do return
	delete(up_buf)
	up_buf = nil

	phone_cua_ws_splice(c, r, ufd)
}

@(private = "file")
phone_cua_is_101_head :: proc(head: string) -> bool {
	return strings.has_prefix(head, "HTTP/1.1 101 ") || strings.has_prefix(head, "HTTP/1.1 101\r\n")
}

// Bidirectional TCP splice between the authenticated phone socket and the loopback Reflex WS socket.
// Closes both ends cleanly as soon as either side disconnects, auth is revoked, or the gateway stops.
@(private = "file")
phone_cua_ws_splice :: proc(c: ^Phone_Conn, r: ^Phone_Request, ufd: i32) {
	gen := sync.atomic_load(&g_phone.auth_gen)
	buf := make([]u8, 64 * 1024)
	defer delete(buf)
	last := dterm_now_ms()
	for {
		if sync.atomic_load(&g_phone.stopping) do return
		if g := sync.atomic_load(&g_phone.auth_gen); g != gen {
			gen = g
			if !phone_still_admitted(c, r) do return
		}
		pfds := [2]posix.pollfd{
			{fd = posix.FD(c.fd), events = {.IN}},
			{fd = posix.FD(ufd), events = {.IN}},
		}
		got := posix.poll(&pfds[0], 2, PHONE_BEAT_MS)
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 {
			if dterm_now_ms() - last > PHONE_CUA_STREAM_IDLE_MS do return
			continue
		}
		last = dterm_now_ms()
		for side in 0 ..< 2 {
			if pfds[side].revents == {} do continue
			src := side == 0 ? c.fd : ufd
			dst := side == 0 ? ufd : c.fd
			n := posix.recv(posix.FD(src), raw_data(buf), len(buf), {})
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 {
				_ = net.shutdown(net.TCP_Socket(dst), .Send)
				return
			}
			if !phone_send_all(dst, string(buf[:n])) do return
		}
	}
}

// ── Proxied HTML Viewer (`GET /api/cua/stream/{stream_id}/view`) ─────────────

// Rewrites the Reflex viewer HTML so browser clients (e.g. iPhone Safari) connect
// back through the signed gateway WebSocket proxy without ever seeing the internal Reflex token.
phone_cua_rewrite_viewer_html :: proc(
	html: string,
	stream_id: string,
	reflex_token: string,
	phone_token: string,
	allocator := context.temp_allocator,
) -> string {
	ws_base := phone_cua_proxy_ws_path(stream_id, context.temp_allocator)
	ws_target := len(phone_token) > 0 ? fmt.tprintf("%s?token=%s", ws_base, phone_token) : ws_base

	out := html
	if len(reflex_token) > 0 {
		old_ws := fmt.tprintf("/ws?token=%s", reflex_token)
		out, _ = strings.replace_all(out, old_ws, ws_target, context.temp_allocator)
		out, _ = strings.replace_all(out, reflex_token, phone_token, context.temp_allocator)
	}
	// Also catch dynamic `'/ws?token='` / `"/ws?token="` patterns if present.
	out, _ = strings.replace_all(out, `"/ws?token="`, fmt.tprintf(`"%s?token="`, ws_base), context.temp_allocator)
	out, _ = strings.replace_all(out, `'/ws?token='`, fmt.tprintf(`'%s?token='`, ws_base), context.temp_allocator)
	return strings.clone(out, allocator)
}

phone_cua_stream_view :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, stream_id: string) {
	if !phone_cua_stream_id_valid(stream_id) {
		phone_error(res, 400, "invalid stream_id")
		return
	}
	target, found := phone_cua_resolve_stream(stream_id, context.temp_allocator)
	if !found {
		phone_error(res, 404, "live stream not found")
		return
	}

	up, dial_err := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = target.port})
	if dial_err != nil {
		phone_error(res, 502, "live stream upstream is unavailable")
		return
	}
	ufd := i32(up)
	defer net.close(up)
	_ = net.set_option(up, .Send_Timeout, time.Millisecond * 2000)

	view_path := len(target.token) > 0 ? fmt.tprintf("/?token=%s", target.token) : "/"
	req := fmt.tprintf("GET %s HTTP/1.0\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n", view_path, target.port)
	if !phone_send_all(ufd, req) {
		phone_error(res, 502, "could not request stream viewer")
		return
	}

	diri_fd_set_blocking(ufd, 0)
	raw := make([dynamic]u8, 0, 16 * 1024, context.temp_allocator)
	if !phone_read_all(ufd, &raw, PHONE_CUA_VIEW_MAX, 3000, &g_phone.stopping) {
		phone_error(res, 502, "stream viewer timed out")
		return
	}
	status, body := phone_http_reply(string(raw[:]))
	if status != 200 || len(body) == 0 {
		phone_error(res, 502, "live stream viewer unavailable")
		return
	}

	phone_tok := sync.atomic_load(&g_phone.tailnet) ? "" : phone_presented_token(r)
	rewritten := phone_cua_rewrite_viewer_html(body, stream_id, target.token, phone_tok, context.temp_allocator)

	// Send with viewer-compatible CSP (allows inline viewer script + same-origin WebSocket).
	res.stream = true
	head := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self' ws: wss:; img-src 'self' blob: data:; frame-ancestors 'none'\r\n\r\n",
		len(rewritten),
	)
	_ = phone_send_all(c.fd, head)
	if r.method != .Head {
		_ = phone_send_all(c.fd, rewritten)
	}
}
