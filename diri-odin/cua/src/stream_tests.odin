package cua

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_stream_token_uniqueness_and_auth_401 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tok1 := stream_generate_token(context.temp_allocator)
	tok2 := stream_generate_token(context.temp_allocator)
	testing.expect_value(t, len(tok1), 32)
	testing.expect_value(t, len(tok2), 32)
	testing.expect(t, tok1 != tok2, "cryptographic tokens must be unique")

	for i := 0; i < len(tok1); i += 1 {
		c := tok1[i]
		is_hex := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
		testing.expect(t, is_hex, "token must be lowercase hex")
	}

	// Valid query param token
	req_ok_q := strings.concatenate({"GET /ws?token=", tok1, " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"}, context.temp_allocator)
	testing.expect(t, stream_check_http_auth(req_ok_q, tok1), "matching query token must pass auth")

	// Valid query param among multiple params
	req_ok_q2 := strings.concatenate({"GET /?foo=1&token=", tok1, "&bar=2 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"}, context.temp_allocator)
	testing.expect(t, stream_check_http_auth(req_ok_q2, tok1), "matching multi-param query token must pass auth")

	// Valid Authorization: Bearer header
	req_ok_hdr := strings.concatenate({"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer ", tok1, "\r\n\r\n"}, context.temp_allocator)
	testing.expect(t, stream_check_http_auth(req_ok_hdr, tok1), "matching Bearer token must pass auth")

	// Missing token => 401
	req_missing := "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
	testing.expect(t, !stream_check_http_auth(req_missing, tok1), "missing token must be rejected (401)")

	// Wrong token => 401
	req_wrong := strings.concatenate({"GET /ws?token=", tok2, " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"}, context.temp_allocator)
	testing.expect(t, !stream_check_http_auth(req_wrong, tok1), "wrong token must be rejected (401)")

	// Wrong Bearer header => 401
	req_wrong_hdr := "GET / HTTP/1.1\r\nAuthorization: Bearer deadbeef\r\n\r\n"
	testing.expect(t, !stream_check_http_auth(req_wrong_hdr, tok1), "wrong Bearer token must be rejected (401)")

	// Empty expected token never authenticates
	testing.expect(t, !stream_check_http_auth(req_ok_q, ""), "empty expected token must fail closed")
}

@(test)
test_stream_ws_rfc6455_accept_key :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Official RFC 6455 §1.3 / §4.2.2 test vector
	accept := stream_ws_accept_key("dGhlIHNhbXBsZSBub25jZQ==", context.temp_allocator)
	testing.expect_value(t, accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

	// Whitespace around header value must be trimmed cleanly
	accept_ws := stream_ws_accept_key("  dGhlIHNhbXBsZSBub25jZQ== \r\n", context.temp_allocator)
	testing.expect_value(t, accept_ws, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
}

@(test)
test_stream_ip_classification_and_url_discovery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Loopback
	testing.expect_value(t, stream_classify_ip_string("127.0.0.1"), Stream_Ip_Class.Loopback)
	testing.expect_value(t, stream_classify_ip_string("127.0.1.9"), Stream_Ip_Class.Loopback)
	testing.expect_value(t, stream_classify_ip_string("::1"), Stream_Ip_Class.Loopback)

	// Private LAN (RFC 1918)
	testing.expect_value(t, stream_classify_ip_string("192.168.1.42"), Stream_Ip_Class.Lan)
	testing.expect_value(t, stream_classify_ip_string("10.0.0.12"), Stream_Ip_Class.Lan)
	testing.expect_value(t, stream_classify_ip_string("172.16.0.1"), Stream_Ip_Class.Lan)
	testing.expect_value(t, stream_classify_ip_string("172.31.255.254"), Stream_Ip_Class.Lan)
	testing.expect_value(t, stream_classify_ip_string("172.15.255.255"), Stream_Ip_Class.Public)
	testing.expect_value(t, stream_classify_ip_string("172.32.0.1"), Stream_Ip_Class.Public)

	// Tailscale CGNAT 100.64.0.0/10 (100.64.0.0 .. 100.127.255.255)
	testing.expect_value(t, stream_classify_ip_string("100.64.0.1"), Stream_Ip_Class.Tailscale)
	testing.expect_value(t, stream_classify_ip_string("100.100.42.7"), Stream_Ip_Class.Tailscale)
	testing.expect_value(t, stream_classify_ip_string("100.127.255.254"), Stream_Ip_Class.Tailscale)
	testing.expect_value(t, stream_classify_ip_string("100.63.255.255"), Stream_Ip_Class.Public)
	testing.expect_value(t, stream_classify_ip_string("100.128.0.1"), Stream_Ip_Class.Public)

	// Invalid / link-local
	testing.expect_value(t, stream_classify_ip_string("169.254.1.2"), Stream_Ip_Class.Unknown)
	testing.expect_value(t, stream_classify_ip_string("0.0.0.0"), Stream_Ip_Class.Unknown)
	testing.expect_value(t, stream_classify_ip_string("not-an-ip"), Stream_Ip_Class.Unknown)
	testing.expect_value(t, stream_classify_ip_string(""), Stream_Ip_Class.Unknown)

	// URL builder: local bind exposes loopback only
	u_local := stream_build_discovered_urls(9876, "abc123", "local", "192.168.1.50", "100.99.88.77", context.temp_allocator)
	testing.expect_value(t, u_local.url, "http://127.0.0.1:9876/?token=abc123")
	testing.expect_value(t, u_local.ws_url, "ws://127.0.0.1:9876/ws?token=abc123")
	testing.expect_value(t, u_local.lan_url, "")
	testing.expect_value(t, u_local.tailscale_url, "")

	// URL builder: lan bind exposes LAN + Tailscale URLs
	u_lan := stream_build_discovered_urls(9876, "abc123", "lan", "192.168.1.50", "100.99.88.77", context.temp_allocator)
	testing.expect_value(t, u_lan.url, "http://192.168.1.50:9876/?token=abc123")
	testing.expect_value(t, u_lan.lan_url, "http://192.168.1.50:9876/?token=abc123")
	testing.expect_value(t, u_lan.tailscale_url, "http://100.99.88.77:9876/?token=abc123")
	testing.expect_value(t, u_lan.ws_url, "ws://192.168.1.50:9876/ws?token=abc123")

	// Live OS interface discovery smoke test (verifies 0 leaks on host)
	_ = stream_discover_urls(9999, "tok", "lan", context.temp_allocator)
}

@(test)
test_reflex_stream_ipc_serialization_and_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Param serialization
	p_start := reflex_build_stream_start_params(4242, 30, 1280, 2500, "lan", 7788, true, context.temp_allocator)
	v_s, err_s := json.parse(transmute([]u8)p_start, allocator = context.temp_allocator)
	testing.expect(t, err_s == .None, "stream_start params must be valid JSON")
	so := v_s.(json.Object)
	testing.expect_value(t, jint(so, "window_id"), 4242)
	testing.expect_value(t, jint(so, "max_fps"), 30)
	testing.expect_value(t, jint(so, "max_width"), 1280)
	testing.expect_value(t, jint(so, "bitrate_kbps"), 2500)
	testing.expect_value(t, jstr(so, "bind"), "lan")
	testing.expect_value(t, jint(so, "port"), 7788)
	testing.expect_value(t, jbool(so, "interactive"), true)

	p_stop_id := reflex_build_stream_stop_params("rx-1", 4242, context.temp_allocator)
	v_st, err_st := json.parse(transmute([]u8)p_stop_id, allocator = context.temp_allocator)
	testing.expect(t, err_st == .None, "stream_stop params must be valid JSON")
	testing.expect_value(t, jstr(v_st.(json.Object), "stream_id"), "rx-1")
	testing.expect_value(t, jint(v_st.(json.Object), "window_id"), 4242)

	p_stop_all := reflex_build_stream_stop_params("all", 0, context.temp_allocator)
	v_sa, err_sa := json.parse(transmute([]u8)p_stop_all, allocator = context.temp_allocator)
	testing.expect(t, err_sa == .None && jbool(v_sa.(json.Object), "all"), "stop all must serialize all:true")

	p_stat := reflex_build_stream_status_params("rx-1", context.temp_allocator)
	v_q, err_q := json.parse(transmute([]u8)p_stat, allocator = context.temp_allocator)
	testing.expect(t, err_q == .None && jstr(v_q.(json.Object), "stream_id") == "rx-1")
	testing.expect_value(t, reflex_build_stream_status_params("", context.temp_allocator), "{}")

	// 2. stream_start response parsing
	r_start, ok_start := reflex_parse_stream_start_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"stream_id":"rx-stream-9","window_id":143111,"url":"http://127.0.0.1:9100/?token=deadbeef","ws_url":"ws://127.0.0.1:9100/ws?token=deadbeef","token":"deadbeef","codec":"h264","bind":"local","port":9100,"width":1170,"height":2532,"max_fps":30,"bitrate_kbps":2500,"interactive":true,"encode_ms":0.74,"first_idr_ms":14.2}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_start && r_start.ok)
	testing.expect_value(t, r_start.stream_id, "rx-stream-9")
	testing.expect_value(t, r_start.window_id, u32(143111))
	testing.expect_value(t, r_start.codec, "h264")
	testing.expect_value(t, r_start.port, 9100)
	testing.expect_value(t, r_start.width, 1170)
	testing.expect_value(t, r_start.height, 2532)
	testing.expect(t, r_start.encode_ms > 0.7 && r_start.encode_ms < 0.8)
	testing.expect(t, r_start.first_idr_ms > 14.0)

	r_fail, ok_fail := reflex_parse_stream_start_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":false,"error":"window not found"}}`,
		context.temp_allocator,
	)
	testing.expect(t, !ok_fail && !r_fail.ok && r_fail.error_msg == "window not found")

	_, ok_rpc_err := reflex_parse_stream_start_resp(`{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}`, context.temp_allocator)
	testing.expect(t, !ok_rpc_err)

	// 3. stream_stop response parsing
	r_stop, ok_stop := reflex_parse_stream_stop_resp(`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"stopped":2,"stream_id":"rx-stream-9"}}`, context.temp_allocator)
	testing.expect(t, ok_stop && r_stop.ok && r_stop.stopped == 2 && r_stop.stream_id == "rx-stream-9")

	// 4. stream_status response parsing (array + single object)
	r_stat, ok_stat := reflex_parse_stream_status_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"streams":[{"stream_id":"rx-1","window_id":55,"port":9100,"width":1280,"height":800,"clients":2,"frames_sent":120,"bytes_sent":480000,"fps":29.5,"encode_ms":0.62,"interactive":true,"active":true}]}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_stat && r_stat.ok && len(r_stat.streams) == 1)
	testing.expect_value(t, r_stat.streams[0].stream_id, "rx-1")
	testing.expect_value(t, r_stat.streams[0].clients, 2)
	testing.expect_value(t, r_stat.streams[0].frames_sent, u64(120))

	r_stat_one, ok_stat_one := reflex_parse_stream_status_resp(
		`{"jsonrpc":"2.0","id":1,"result":{"ok":true,"stream_id":"rx-solo","window_id":77,"clients":1,"active":true}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_stat_one && r_stat_one.ok && len(r_stat_one.streams) == 1 && r_stat_one.streams[0].stream_id == "rx-solo")

	// 5. Graceful no-op when Reflex socket is absent
	old_sock := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
	old_bin := os.get_env("DIRI_REFLEX_BIN", context.temp_allocator)
	os.set_env("DIRI_REFLEX_SOCKET", "/tmp/diri-reflex-nonexistent-stream-test.sock")
	os.set_env("DIRI_REFLEX_BIN", "/tmp/diri-reflex-nonexistent-stream-bin")
	defer {
		if len(old_sock) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old_sock) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
		if len(old_bin) > 0 { os.set_env("DIRI_REFLEX_BIN", old_bin) } else { os.unset_env("DIRI_REFLEX_BIN") }
	}
	_, s_off := reflex_sidecar_stream_start(123, 30, 1280, 2500, "local", 0, true, context.temp_allocator)
	testing.expect(t, !s_off, "stream_start must return false when reflex absent")
	_, st_off := reflex_sidecar_stream_stop("rx-1", 123, context.temp_allocator)
	testing.expect(t, !st_off, "stream_stop must return false when reflex absent")
	_, q_off := reflex_sidecar_stream_status("rx-1", context.temp_allocator)
	testing.expect(t, !q_off, "stream_status must return false when reflex absent")
}

@(test)
test_cua_stream_mcp_schema_and_dispatch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer stream_shutdown_all()

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}

	// 1. tools/list contains cua_stream with valid schema and short description (<= 400 chars)
	list, _ := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	defer delete(list)
	v, err := json.parse(transmute([]u8)list, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "tools/list must be valid JSON")
	tools := v.(json.Object)["result"].(json.Object)["tools"].(json.Array)

	found_stream := false
	for item in tools {
		tobj := item.(json.Object)
		if jstr(tobj, "name") == "cua_stream" {
			found_stream = true
			desc := jstr(tobj, "description")
			testing.expect(t, len(desc) > 20 && len(desc) <= 400, "cua_stream description must stay <= 400 chars")
			props := tobj["inputSchema"].(json.Object)["properties"].(json.Object)
			_, has_action := props["action"]
			_, has_surface := props["surface"]
			_, has_bind := props["bind"]
			_, has_interactive := props["interactive"]
			testing.expect(t, has_action && has_surface && has_bind && has_interactive)
		}
	}
	testing.expect(t, found_stream, "cua_stream must be exposed in tools/list")

	// 2. status on empty registry returns count: 0
	s_val, _ := json.parse(transmute([]u8)string(`{"action":"status"}`), allocator = context.temp_allocator)
	s_pay, s_err := mcp_dispatch_tool(&ctx, "cua_stream", s_val.(json.Object), context.temp_allocator)
	testing.expect(t, !s_err, "cua_stream status must succeed")
	sv, _ := json.parse(transmute([]u8)s_pay, allocator = context.temp_allocator)
	testing.expect(t, jbool(sv.(json.Object), "ok") && jint(sv.(json.Object), "count") == 0)

	// 3. stop with no active streams returns stopped: 0
	st_val, _ := json.parse(transmute([]u8)string(`{"action":"stop","stream_id":"all"}`), allocator = context.temp_allocator)
	st_pay, st_err := mcp_dispatch_tool(&ctx, "cua_stream", st_val.(json.Object), context.temp_allocator)
	testing.expect(t, !st_err)
	stv, _ := json.parse(transmute([]u8)st_pay, allocator = context.temp_allocator)
	testing.expect(t, jbool(stv.(json.Object), "ok") && jint(stv.(json.Object), "stopped") == 0)

	// 4. start with missing surface returns error cleanly
	bad_val, _ := json.parse(transmute([]u8)string(`{"action":"start"}`), allocator = context.temp_allocator)
	_, bad_err := mcp_dispatch_tool(&ctx, "cua_stream", bad_val.(json.Object), context.temp_allocator)
	testing.expect(t, bad_err, "start without surface must error cleanly")

	// 5. cua_act op:"stream" routes through orchestration script & skills allow-list
	testing.expect(t, skills_is_allowed_op("stream"), "skills must allow op:stream")
	act_v, _ := json.parse(transmute([]u8)string(`{"actions":[{"op":"stream","action":"status","as":"st"}]}`), allocator = context.temp_allocator)
	act_pay, act_err := mcp_dispatch_tool(&ctx, "cua_act", act_v.(json.Object), context.temp_allocator)
	testing.expect(t, !act_err, "cua_act op:stream status must succeed")
	testing.expect(t, strings.contains(act_pay, `"ok":true`) && strings.contains(act_pay, `"st"`))

	// 6. Viewer HTML escapes surface name and embeds token cleanly
	html := stream_viewer_html("tab:<script>", "0123456789abcdef0123456789abcdef", true, context.temp_allocator)
	testing.expect(t, strings.contains(html, "tab:&lt;script&gt;"), "HTML must escape surface title")
	testing.expect(t, strings.contains(html, "0123456789abcdef0123456789abcdef"), "HTML must embed token")
	testing.expect(t, strings.contains(html, "INTERACTIVE=true"))
}
