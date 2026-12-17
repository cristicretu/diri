package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "../sysport/posix"

@(test)
test_phone_cua_unwrap_streams_json :: proc(t: ^testing.T) {
	empty := phone_cua_unwrap_streams_json("", context.temp_allocator)
	testing.expect_value(t, empty, `{"streams":[]}`)

	malformed := phone_cua_unwrap_streams_json("not json", context.temp_allocator)
	testing.expect_value(t, malformed, `{"streams":[]}`)

	rpc := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"streams":[{"stream_id":"s1","wid":42,"title":"Safari","app":"Safari","port":8765,"url":"http://127.0.0.1:8765/?token=abc","lan_url":"http://192.168.1.5:8765/?token=abc","tailscale_url":"http://100.64.0.2:8765/?token=abc","width":1280,"height":800,"interactive":true}]}}`
	out := phone_cua_unwrap_streams_json(rpc, context.temp_allocator)
	testing.expect(t, strings.contains(out, `"streams":[`), "expected streams array")
	testing.expect(t, strings.contains(out, `"stream_id":"s1"`), "expected stream_id")
	testing.expect(t, strings.contains(out, `"tailscale_url":"http://100.64.0.2:8765/?token=abc"`), "expected tailscale_url")
	testing.expect(t, strings.contains(out, `"proxy_ws_path":"/api/cua/stream/s1/ws"`), "expected proxy_ws_path injected")
}

@(test)
test_phone_cua_build_start_params :: proc(t: ^testing.T) {
	v_bad, _ := json.parse(transmute([]u8)string(`{"max_fps":30}`), allocator = context.temp_allocator)
	_, ok_bad := phone_cua_build_start_params(v_bad.(json.Object), context.temp_allocator)
	testing.expect(t, !ok_bad, "missing window_id must fail")

	v_ok, _ := json.parse(transmute([]u8)string(`{"window_id":1234,"max_fps":120,"max_width":1440,"bind":"local","interactive":false}`), allocator = context.temp_allocator)
	params, ok := phone_cua_build_start_params(v_ok.(json.Object), context.temp_allocator)
	testing.expect(t, ok, "valid body must succeed")
	testing.expect(t, strings.contains(params, `"window_id":1234`), "window_id preserved")
	testing.expect(t, strings.contains(params, `"max_fps":60`), "fps clamped to 60")
	testing.expect(t, strings.contains(params, `"bind":"local"`), "bind preserved")
	testing.expect(t, strings.contains(params, `"interactive":false`), "interactive preserved")
}

@(test)
test_phone_cua_stream_id_and_rpc_resolution :: proc(t: ^testing.T) {
	testing.expect(t, phone_cua_stream_id_valid("rx-stream_01"))
	testing.expect(t, phone_cua_stream_id_valid("A"))
	testing.expect(t, !phone_cua_stream_id_valid(""))
	testing.expect(t, !phone_cua_stream_id_valid("../etc"))
	testing.expect(t, !phone_cua_stream_id_valid("a/b"))
	testing.expect(t, !phone_cua_stream_id_valid("has space"))
	testing.expect(t, !phone_cua_stream_id_valid(strings.repeat("a", 65, context.temp_allocator)))

	// Array format with token embedded in URL
	rpc_url := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"streams":[{"stream_id":"s1","port":64003,"url":"http://127.0.0.1:64003/?token=rx_tok_123"}]}}`
	t1, ok1 := phone_cua_find_stream_in_rpc(rpc_url, "s1", context.temp_allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, t1.port, 64003)
	testing.expect_value(t, t1.token, "rx_tok_123")

	// Explicit token field takes precedence
	rpc_explicit := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"streams":[{"stream_id":"s2","port":9100,"token":"explicit_tok","url":"http://127.0.0.1:9100/?token=other"}]}}`
	t2, ok2 := phone_cua_find_stream_in_rpc(rpc_explicit, "s2", context.temp_allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, t2.port, 9100)
	testing.expect_value(t, t2.token, "explicit_tok")

	// Single-object result format
	rpc_single := `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"stream_id":"solo","port":9200,"ws_url":"ws://127.0.0.1:9200/ws?token=solo_tok"}}`
	t3, ok3 := phone_cua_find_stream_in_rpc(rpc_single, "solo", context.temp_allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, t3.port, 9200)
	testing.expect_value(t, t3.token, "solo_tok")

	// Unknown stream_id fails closed
	_, ok_miss := phone_cua_find_stream_in_rpc(rpc_url, "missing", context.temp_allocator)
	testing.expect(t, !ok_miss)

	// HTML viewer rewrite replaces internal reflex token & WS path cleanly
	html := `<script>const ws = new WebSocket("ws://" + location.host + "/ws?token=rx_secret");</script>`
	rewritten := phone_cua_rewrite_viewer_html(html, "s1", "rx_secret", "phone_tok_77", context.temp_allocator)
	testing.expect(t, strings.contains(rewritten, "/api/cua/stream/s1/ws?token=phone_tok_77"))
	testing.expect(t, !strings.contains(rewritten, "rx_secret"))
}

// ── End-to-End Integration Test for Gateway WS Stream Proxy ──────────────────

@(private = "file")
Fake_Reflex_UDS :: struct {
	path:     cstring,
	lfd:      posix.FD,
	response: string, // heap
	stop:     bool,
	th:       ^thread.Thread,
}

@(private = "file")
fake_reflex_start :: proc(f: ^Fake_Reflex_UDS, dir: string, response: string) -> bool {
	f.path = strings.clone_to_cstring(fmt.tprintf("%s/reflex.sock", dir))
	f.response = strings.clone(response)
	f.lfd = posix.FD(diri_uds_listen(f.path))
	if f.lfd < 0 do return false
	f.th = thread.create_and_start_with_poly_data(f, proc(f: ^Fake_Reflex_UDS) {
		context = runtime.default_context()
		for !sync.atomic_load(&f.stop) {
			pfd := posix.pollfd{fd = f.lfd, events = {.IN}}
			if posix.poll(&pfd, 1, 20) <= 0 do continue
			c := posix.accept(f.lfd, nil, nil)
			if c < 0 do continue
			b: [2048]u8
			cfd := posix.pollfd{fd = c, events = {.IN}}
			_ = posix.poll(&cfd, 1, 1000)
			_ = posix.recv(c, &b[0], len(b), {})
			_ = posix.send(c, raw_data(f.response), len(f.response), {})
			posix.close(c)
		}
	})
	return f.th != nil
}

@(private = "file")
fake_reflex_stop :: proc(f: ^Fake_Reflex_UDS) {
	sync.atomic_store(&f.stop, true)
	if f.th != nil {
		thread.join(f.th)
		thread.destroy(f.th)
	}
	if f.lfd >= 0 do posix.close(f.lfd)
	delete(f.response)
	delete(f.path)
}

@(private = "file")
Mock_WS_Server :: struct {
	lsock:          net.TCP_Socket,
	port:           int,
	stop:           bool,
	th:             ^thread.Thread,
	mu:             sync.Mutex,
	last_req_line:  string, // heap (runtime.heap_allocator)
	received_click: []u8,   // heap (runtime.heap_allocator)
	server_frames:  []u8,   // not owned (static)
	ack_frame:      []u8,   // not owned (static)
	viewer_html:    string, // not owned (static)
	ws_conns:       int,
	eof_seen:       int,
}

@(private = "file")
mock_ws_recv_exact :: proc(fd: i32, dst: []u8, timeout_ms: i64) -> int {
	got := 0
	deadline := dterm_now_ms() + timeout_ms
	for got < len(dst) {
		left := deadline - dterm_now_ms()
		if left <= 0 do break
		pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
		if posix.poll(&pfd, 1, i32(min(left, 50))) <= 0 do continue
		n := posix.recv(posix.FD(fd), raw_data(dst[got:]), len(dst[got:]), {})
		if n <= 0 do break
		got += int(n)
	}
	return got
}

@(private = "file")
mock_ws_start :: proc(m: ^Mock_WS_Server) -> bool {
	lsock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return false
	m.lsock = lsock
	m.port = int(diri_phone_local_port(i32(lsock)))
	m.th = thread.create_and_start_with_poly_data(m, proc(m: ^Mock_WS_Server) {
		context = runtime.default_context()
		lfd := i32(m.lsock)
		for !sync.atomic_load(&m.stop) {
			pfd := posix.pollfd{fd = posix.FD(lfd), events = {.IN}}
			if posix.poll(&pfd, 1, 20) <= 0 do continue
			csock, _, aerr := net.accept_tcp(m.lsock)
			if aerr != nil do continue
			cfd := i32(csock)

			head_buf := make([dynamic]u8, 0, 2048, context.temp_allocator)
			deadline := dterm_now_ms() + 2000
			he := 0
			for he == 0 && dterm_now_ms() < deadline {
				cpfd := posix.pollfd{fd = posix.FD(cfd), events = {.IN}}
				if posix.poll(&cpfd, 1, 50) <= 0 do continue
				tmp: [1024]u8 = ---
				n := posix.recv(posix.FD(cfd), &tmp[0], len(tmp), {})
				if n <= 0 do break
				append(&head_buf, ..tmp[:n])
				he = phone_head_end(head_buf[:])
			}
			if he <= 0 {
				net.close(csock)
				free_all(context.temp_allocator)
				continue
			}

			req_str := string(head_buf[:he])
			nl := strings.index(req_str, "\r\n")
			req_line := nl > 0 ? req_str[:nl] : req_str

			// Serve HTML viewer on GET /?token=...
			if strings.has_prefix(req_line, "GET /?") || strings.has_prefix(req_line, "GET / ") {
				reply := fmt.tprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
					len(m.viewer_html), m.viewer_html,
				)
				_ = phone_send_all(cfd, reply)
				net.close(csock)
				free_all(context.temp_allocator)
				continue
			}

			// WebSocket upgrade path
			sync.mutex_lock(&m.mu)
			delete(m.last_req_line, runtime.heap_allocator())
			m.last_req_line = strings.clone(req_line, runtime.heap_allocator())
			m.ws_conns += 1
			sync.mutex_unlock(&m.mu)

			// Send 101 Switching Protocols + immediately pipelined binary H.264 + stats WS frames.
			upgrade_resp := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
			_ = phone_send_all(cfd, upgrade_resp)
			if len(m.server_frames) > 0 {
				_ = phone_send_all(cfd, string(m.server_frames))
			}

			// Wait for client click payload (exact bytes) or EOF.
			click_buf := make([]u8, 256, context.temp_allocator)
			got := 0
			wait_end := dterm_now_ms() + 2000
			for !sync.atomic_load(&m.stop) && dterm_now_ms() < wait_end {
				cpfd := posix.pollfd{fd = posix.FD(cfd), events = {.IN}}
				if posix.poll(&cpfd, 1, 30) <= 0 do continue
				n := posix.recv(posix.FD(cfd), raw_data(click_buf[got:]), len(click_buf[got:]), {})
				if n <= 0 {
					sync.mutex_lock(&m.mu)
					m.eof_seen += 1
					sync.mutex_unlock(&m.mu)
					break
				}
				got += int(n)
				// Once we received the click JSON frame, record it and send ack frame, then wait for clean EOF.
				if strings.contains(string(click_buf[:got]), `"type":"click"`) {
					sync.mutex_lock(&m.mu)
					delete(m.received_click, runtime.heap_allocator())
					m.received_click = make([]u8, got, runtime.heap_allocator())
					copy(m.received_click, click_buf[:got])
					sync.mutex_unlock(&m.mu)
					if len(m.ack_frame) > 0 {
						_ = phone_send_all(cfd, string(m.ack_frame))
					}
					// Wait for client teardown EOF
					eof_buf: [64]u8 = ---
					eof_end := dterm_now_ms() + 2000
					for !sync.atomic_load(&m.stop) && dterm_now_ms() < eof_end {
						epfd := posix.pollfd{fd = posix.FD(cfd), events = {.IN}}
						if posix.poll(&epfd, 1, 20) <= 0 do continue
						en := posix.recv(posix.FD(cfd), &eof_buf[0], len(eof_buf), {})
						if en <= 0 {
							sync.mutex_lock(&m.mu)
							m.eof_seen += 1
							sync.mutex_unlock(&m.mu)
							break
						}
					}
					break
				}
			}

			net.close(csock)
			free_all(context.temp_allocator)
		}
	})
	return m.th != nil
}

@(private = "file")
mock_ws_stop :: proc(m: ^Mock_WS_Server) {
	sync.atomic_store(&m.stop, true)
	if m.th != nil {
		thread.join(m.th)
		thread.destroy(m.th)
	}
	net.close(m.lsock)
	delete(m.last_req_line, runtime.heap_allocator())
	delete(m.received_click, runtime.heap_allocator())
}

// Helper: build an unmasked RFC 6455 WebSocket frame (opcode 0x82 = binary, 0x81 = text).
@(private = "file")
make_ws_frame :: proc(fin_opcode: u8, payload: []u8, allocator := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(payload) + 4, allocator)
	append(&out, fin_opcode)
	assert(len(payload) < 126)
	append(&out, u8(len(payload)))
	append(&out, ..payload)
	return out[:]
}

@(private = "file")
http_roundtrip :: proc(port: int, raw_req: string, allocator := context.temp_allocator) -> (resp: string, ok: bool) {
	sock, err := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = port})
	if err != nil do return "", false
	defer net.close(sock)
	fd := i32(sock)
	if !phone_send_all(fd, raw_req) do return "", false
	diri_fd_set_blocking(fd, 0)
	buf := make([dynamic]u8, 0, 4096, allocator)
	_ = phone_read_all(fd, &buf, 64 * 1024, 3000)
	return string(buf[:]), len(buf) > 0
}

@(test)
test_phone_cua_ws_proxy_e2e :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu) // phone_tests.odin: the folder, config and gateway are global
	dir := fmt.aprintf("%s/diri-cua-ws-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory(dir)
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	prev_dir := g_phone_dir_override
	prev_port := g_phone_test_port
	prev_reflex := g_phone_cua_reflex_sock
	prev_cfg := g_phone_cfg
	g_phone_dir_override = dir
	g_phone_test_port = 0
	g_phone_cfg = {loaded = true, enabled = true, tailnet = false}
	defer {
		phone_stop()
		g_phone_dir_override = prev_dir
		g_phone_test_port = prev_port
		g_phone_cua_reflex_sock = prev_reflex
		g_phone_cfg = prev_cfg
	}

	testing.expect(t, phone_token_ensure(), "token ensure")
	phone_tok, has_tok := phone_token_load()
	testing.expect(t, has_tok && len(phone_tok) > 0)
	phone_tok_owned := strings.clone(phone_tok)
	defer delete(phone_tok_owned)

	// Build bit-exact server -> client H.264 binary frame + stats text frame + ack frame.
	h264_payload := [?]u8{0x01, 0x01, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x03, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0xE2, 0x40, 0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x21}
	stats_payload := `{"type":"stats","wid":42,"fps":30}`
	f1 := make_ws_frame(0x82, h264_payload[:], context.temp_allocator)
	f2 := make_ws_frame(0x81, transmute([]u8)stats_payload, context.temp_allocator)
	expected_server_bytes := make([dynamic]u8, 0, len(f1) + len(f2))
	defer delete(expected_server_bytes)
	append(&expected_server_bytes, ..f1)
	append(&expected_server_bytes, ..f2)

	ack_payload := [?]u8{0x04, 0xFF, 0xD8, 0xFF, 0xD9}
	ack_frame := make_ws_frame(0x82, ack_payload[:], context.allocator)
	defer delete(ack_frame)

	mock_ws := Mock_WS_Server{
		server_frames = expected_server_bytes[:],
		ack_frame     = ack_frame,
		viewer_html   = `<!doctype html><script>const u = "/ws?token=reflex_secret_42";</script>`,
	}
	testing.expect(t, mock_ws_start(&mock_ws), "mock ws server start")
	defer mock_ws_stop(&mock_ws)

	reflex_resp := fmt.tprintf(
		`{{"jsonrpc":"2.0","id":1,"result":{{"ok":true,"streams":[{{"stream_id":"rx-live-1","wid":42,"title":"Safari","app":"Safari","port":%d,"url":"http://127.0.0.1:%d/?token=reflex_secret_42","lan_url":"http://192.168.1.10:%d/?token=reflex_secret_42","tailscale_url":"http://100.64.0.9:%d/?token=reflex_secret_42","width":1280,"height":800,"interactive":true}}]}}}}` + "\n",
		mock_ws.port, mock_ws.port, mock_ws.port, mock_ws.port,
	)
	fake_reflex: Fake_Reflex_UDS
	testing.expect(t, fake_reflex_start(&fake_reflex, dir, reflex_resp), "fake reflex uds start")
	defer fake_reflex_stop(&fake_reflex)
	g_phone_cua_reflex_sock = string(fake_reflex.path)

	// Start the real phone gateway on loopback ephemeral port.
	d: Daemon
	testing.expect(t, phone_start(&d), "phone gateway start")
	gw_port := 0
	for _ in 0 ..< 200 {
		if sync.atomic_load(&g_phone.state) == .On {
			gw_port = int(sync.atomic_load(&g_phone.port))
			if gw_port > 0 do break
		}
		diri_sleep_ms(5)
	}
	testing.expect(t, gw_port > 0, "gateway bound loopback port")

	// 1. Unauthorized (missing token) -> 401
	unauth_req := fmt.tprintf(
		"GET /api/cua/stream/rx-live-1/ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nConnection: close\r\n\r\n",
		gw_port,
	)
	unauth_resp, uok := http_roundtrip(gw_port, unauth_req, context.temp_allocator)
	testing.expect(t, uok && strings.has_prefix(unauth_resp, "HTTP/1.1 401 "), "missing token must get 401")

	// 2. Wrong token -> 401
	bad_tok_req := fmt.tprintf(
		"GET /api/cua/stream/rx-live-1/ws?token=wrongtok HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		gw_port,
	)
	bad_tok_resp, btok := http_roundtrip(gw_port, bad_tok_req, context.temp_allocator)
	testing.expect(t, btok && strings.has_prefix(bad_tok_resp, "HTTP/1.1 401 "), "wrong token must get 401")

	// 3. Unknown stream_id -> 404
	miss_req := fmt.tprintf(
		"GET /api/cua/stream/unknown-stream/ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAuthorization: Bearer %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		gw_port, phone_tok_owned,
	)
	miss_resp, mok := http_roundtrip(gw_port, miss_req, context.temp_allocator)
	testing.expect(t, mok && strings.has_prefix(miss_resp, "HTTP/1.1 404 "), "unknown stream_id must get 404")

	// 4. GET /api/cua/streams returns proxy_ws_path
	list_req := fmt.tprintf(
		"GET /api/cua/streams HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAuthorization: Bearer %s\r\nConnection: close\r\n\r\n",
		gw_port, phone_tok_owned,
	)
	list_resp, lok := http_roundtrip(gw_port, list_req, context.temp_allocator)
	testing.expect(t, lok && strings.has_prefix(list_resp, "HTTP/1.1 200 "), "GET /api/cua/streams must succeed")
	testing.expect(t, strings.contains(list_resp, `"proxy_ws_path":"/api/cua/stream/rx-live-1/ws"`), "streams list must include proxy_ws_path")

	// 5. Full WebSocket upgrade & bidirectional splice (Bearer auth + mode=jpeg preserved)
	{
		csock, derr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = gw_port})
		testing.expect(t, derr == nil, "connect to gateway")
		cfd := i32(csock)

		ws_req := fmt.tprintf(
			"GET /api/cua/stream/rx-live-1/ws?mode=jpeg HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAuthorization: Bearer %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
			gw_port, phone_tok_owned,
		)
		testing.expect(t, phone_send_all(cfd, ws_req), "send upgrade request")

		// Read 101 response headers + server->client H.264 & stats frames bit-for-bit.
		recv_buf := make([dynamic]u8, 0, 2048, context.temp_allocator)
		he := 0
		deadline := dterm_now_ms() + 3000
		for dterm_now_ms() < deadline {
			if he > 0 && len(recv_buf) >= he + len(expected_server_bytes) do break
			pfd := posix.pollfd{fd = posix.FD(cfd), events = {.IN}}
			if posix.poll(&pfd, 1, 50) <= 0 do continue
			tmp: [1024]u8 = ---
			n := posix.recv(posix.FD(cfd), &tmp[0], len(tmp), {})
			if n <= 0 do break
			append(&recv_buf, ..tmp[:n])
			if he == 0 do he = phone_head_end(recv_buf[:])
		}

		testing.expect(t, he > 0, "received 101 headers")
		testing.expect(t, strings.has_prefix(string(recv_buf[:he]), "HTTP/1.1 101 Switching Protocols"), "must relay 101 Switching Protocols")
		testing.expect(t, strings.contains(string(recv_buf[:he]), "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), "must preserve Sec-WebSocket-Accept")

		body_bytes := recv_buf[he:]
		testing.expect_value(t, len(body_bytes), len(expected_server_bytes))
		if len(body_bytes) == len(expected_server_bytes) {
			testing.expect(t, string(body_bytes) == string(expected_server_bytes[:]), "server -> client binary H.264 + stats frames must match bit-for-bit")
		}

		// Verify upstream saw internal reflex token + mode=jpeg.
		sync.mutex_lock(&mock_ws.mu)
		req_line := strings.clone(mock_ws.last_req_line, context.temp_allocator)
		sync.mutex_unlock(&mock_ws.mu)
		testing.expect_value(t, req_line, "GET /ws?token=reflex_secret_42&mode=jpeg HTTP/1.1")

		// Client -> Server click JSON frame
		click_json := `{"type":"click","nx":0.5,"ny":0.5,"button":"left","count":1}`
		click_frame := make_ws_frame(0x81, transmute([]u8)click_json, context.temp_allocator)
		testing.expect(t, phone_send_all(cfd, string(click_frame)), "send client click frame")

		// Wait for server ack frame proving full round-trip splice
		ack_got := make([]u8, len(ack_frame), context.temp_allocator)
		ack_n := mock_ws_recv_exact(cfd, ack_got, 2000)
		testing.expect_value(t, ack_n, len(ack_frame))
		testing.expect(t, string(ack_got[:ack_n]) == string(ack_frame), "ack frame bit-for-bit")

		// Verify upstream received the exact client click frame bytes.
		sync.mutex_lock(&mock_ws.mu)
		got_click := strings.clone(string(mock_ws.received_click), context.temp_allocator)
		sync.mutex_unlock(&mock_ws.mu)
		testing.expect_value(t, got_click, string(click_frame))

		// Clean client disconnect -> upstream sees EOF promptly.
		net.close(csock)
		eof_deadline := dterm_now_ms() + 2000
		eof_ok := false
		for dterm_now_ms() < eof_deadline {
			sync.mutex_lock(&mock_ws.mu)
			eof_ok = mock_ws.eof_seen >= 1
			sync.mutex_unlock(&mock_ws.mu)
			if eof_ok do break
			diri_sleep_ms(10)
		}
		testing.expect(t, eof_ok, "upstream socket must close cleanly on client disconnect")
	}

	// 6. Query-param token auth (`?token=<phone_token>`) also works for WebSocket upgrade
	{
		csock, derr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = gw_port})
		testing.expect(t, derr == nil, "connect for query token test")
		cfd := i32(csock)
		ws_req := fmt.tprintf(
			"GET /api/cua/stream/rx-live-1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
			phone_tok_owned, gw_port,
		)
		testing.expect(t, phone_send_all(cfd, ws_req))
		head_got := make([]u8, 128, context.temp_allocator)
		n := mock_ws_recv_exact(cfd, head_got[:32], 2000)
		testing.expect(t, n > 0 && strings.has_prefix(string(head_got[:n]), "HTTP/1.1 101 Switching Protocols"), "query token WS upgrade must succeed")
		net.close(csock)
	}

	// 7. Proxied HTML viewer rewrites WS path and hides internal reflex token
	view_req := fmt.tprintf(
		"GET /api/cua/stream/rx-live-1/view?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n",
		phone_tok_owned, gw_port,
	)
	view_resp, vok := http_roundtrip(gw_port, view_req, context.temp_allocator)
	testing.expect(t, vok && strings.has_prefix(view_resp, "HTTP/1.1 200 OK"), "proxied HTML viewer must return 200")
	testing.expect(t, strings.contains(view_resp, fmt.tprintf("/api/cua/stream/rx-live-1/ws?token=%s", phone_tok_owned)), "viewer HTML must point at gateway WS proxy")
	testing.expect(t, !strings.contains(view_resp, "reflex_secret_42"), "viewer HTML must never leak internal reflex token")
}
