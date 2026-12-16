package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PURE ODIN RFC 6455 WEBSOCKET + CHROME DEVTOOLS PROTOCOL (CDP) DRIVER
//
// 100% cross-platform (macOS, Linux, Windows). Zero external dependencies.
// Controls background tabs in a 100-tab Chrome window via CDP without switching
// the user's active tab, stealing focus, or moving the hardware cursor.
// ═════════════════════════════════════════════════════════════════════════════

CDP_DEFAULT_PORT :: 9222

Ws_Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

Ws_Frame :: struct {
	fin:     bool,
	opcode:  Ws_Opcode,
	payload: []u8,
}

// Encodes an RFC 6455 WebSocket frame (masked when `mask=true`, required for client->server).
ws_encode_frame :: proc(
	opcode: Ws_Opcode,
	payload: []u8,
	mask := true,
	mask_key := [4]u8{0x37, 0xFA, 0x21, 0x3D},
	allocator := context.allocator,
) -> []u8 {
	plen := len(payload)
	hdr_len := 2
	if plen >= 126 && plen <= 65535 {
		hdr_len += 2
	} else if plen > 65535 {
		hdr_len += 8
	}
	if mask do hdr_len += 4

	buf := make([]u8, hdr_len + plen, allocator)
	buf[0] = 0x80 | u8(opcode)
	mask_bit: u8 = mask ? 0x80 : 0x00

	off := 2
	if plen < 126 {
		buf[1] = mask_bit | u8(plen)
	} else if plen <= 65535 {
		buf[1] = mask_bit | 126
		buf[2] = u8((plen >> 8) & 0xFF)
		buf[3] = u8(plen & 0xFF)
		off = 4
	} else {
		buf[1] = mask_bit | 127
		u64len := u64(plen)
		for i := 0; i < 8; i += 1 {
			buf[2 + i] = u8((u64len >> uint(56 - i * 8)) & 0xFF)
		}
		off = 10
	}

	if mask {
		buf[off + 0] = mask_key[0]
		buf[off + 1] = mask_key[1]
		buf[off + 2] = mask_key[2]
		buf[off + 3] = mask_key[3]
		off += 4
		for i := 0; i < plen; i += 1 {
			buf[off + i] = payload[i] ~ mask_key[i & 3]
		}
	} else if plen > 0 {
		copy(buf[off:], payload)
	}
	return buf
}

// Decodes one RFC 6455 WebSocket frame from `data`. Returns `(frame, consumed_bytes, ok)`.
ws_decode_frame :: proc(
	data: []u8,
	allocator := context.allocator,
) -> (frame: Ws_Frame, consumed: int, ok: bool) {
	if len(data) < 2 do return {}, 0, false

	frame.fin = (data[0] & 0x80) != 0
	frame.opcode = Ws_Opcode(data[0] & 0x0F)
	masked := (data[1] & 0x80) != 0
	plen := u64(data[1] & 0x7F)

	off := 2
	if plen == 126 {
		if len(data) < 4 do return {}, 0, false
		plen = (u64(data[2]) << 8) | u64(data[3])
		off = 4
	} else if plen == 127 {
		if len(data) < 10 do return {}, 0, false
		plen = 0
		for i := 0; i < 8; i += 1 {
			plen = (plen << 8) | u64(data[2 + i])
		}
		off = 10
	}

	mask_key: [4]u8
	if masked {
		if len(data) < off + 4 do return {}, 0, false
		copy(mask_key[:], data[off:off + 4])
		off += 4
	}

	// Guard against absurd frames (16 MiB cap)
	if plen > 16 * 1024 * 1024 do return {}, 0, false
	total := off + int(plen)
	if len(data) < total do return {}, 0, false

	payload := make([]u8, int(plen), allocator)
	if masked {
		for i := 0; i < int(plen); i += 1 {
			payload[i] = data[off + i] ~ mask_key[i & 3]
		}
	} else if plen > 0 {
		copy(payload, data[off:total])
	}
	frame.payload = payload
	return frame, total, true
}

// ── Localhost HTTP/1.1 & WebSocket Client Helpers ────────────────────────────

cdp_resolve_port :: proc() -> int {
	if p := os.get_env("DIRI_CUA_CDP_PORT", context.temp_allocator); len(p) > 0 {
		if v, ok := strconv.parse_int(strings.trim_space(p)); ok && v > 0 && v < 65536 {
			return v
		}
	}
	return CDP_DEFAULT_PORT
}

cdp_http_request :: proc(
	host: string,
	port: int,
	method: string,
	path: string,
	body := "",
	content_type := "",
	timeout_ms := 800,
	allocator := context.temp_allocator,
) -> (resp_body: string, status: int, ok: bool) {
	ep := net.Endpoint{
		address = net.IP4_Loopback,
		port    = port,
	}
	if len(host) > 0 && host != "127.0.0.1" && host != "localhost" {
		if parsed, pok := net.parse_endpoint(fmt.tprintf("%s:%d", host, port)); pok {
			ep = parsed
		}
	}

	sock, derr := net.dial_tcp(ep)
	if derr != nil do return "", 0, false
	defer net.close(sock)

	_ = net.set_option(sock, .Receive_Timeout, time.Duration(timeout_ms) * time.Millisecond)
	_ = net.set_option(sock, .Send_Timeout, time.Duration(timeout_ms) * time.Millisecond)

	req_sb: strings.Builder
	strings.builder_init(&req_sb, context.temp_allocator)
	fmt.sbprintf(&req_sb, "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n", method, path, port)
	if len(body) > 0 {
		if len(content_type) > 0 {
			fmt.sbprintf(&req_sb, "Content-Type: %s\r\n", content_type)
		}
		fmt.sbprintf(&req_sb, "Content-Length: %d\r\n", len(body))
	}
	strings.write_string(&req_sb, "\r\n")
	if len(body) > 0 {
		strings.write_string(&req_sb, body)
	}

	req_bytes := transmute([]u8)strings.to_string(req_sb)
	if _, serr := net.send_tcp(sock, req_bytes); serr != nil {
		return "", 0, false
	}

	raw := make([dynamic]u8, 0, 4096, context.temp_allocator)
	tmp: [4096]u8
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if n > 0 {
			append(&raw, ..tmp[:n])
			if len(raw) > 8 * 1024 * 1024 do break
			// Chrome's DevTools HTTP server ignores `Connection: close`; stop as
			// soon as Content-Length is satisfied instead of waiting for the
			// receive timeout (that wait was a flat second on every spawn_tab).
			if http_response_complete(raw[:]) do break
		}
		if rerr != nil || n == 0 do break
	}

	full := string(raw[:])
	sep := strings.index(full, "\r\n\r\n")
	if sep < 0 do return "", 0, false

	// Parse status code from "HTTP/1.1 200 OK"
	hdr := full[:sep]
	if sp := strings.index_byte(hdr, ' '); sp >= 0 {
		rest := hdr[sp + 1:]
		if sp2 := strings.index_byte(rest, ' '); sp2 >= 0 {
			if code, cok := strconv.parse_int(rest[:sp2]); cok {
				status = code
			}
		}
	}

	resp_body = strings.clone(full[sep + 4:], allocator)
	return resp_body, status, status >= 200 && status < 300
}

http_response_complete :: proc(raw: []u8) -> bool {
	full := string(raw)
	sep := strings.index(full, "\r\n\r\n")
	if sep < 0 do return false
	hdr := strings.to_lower(full[:sep], context.temp_allocator)
	idx := strings.index(hdr, "content-length:")
	if idx < 0 do return false
	rest := hdr[idx + len("content-length:"):]
	if nl := strings.index_byte(rest, '\r'); nl >= 0 do rest = rest[:nl]
	n, ok := strconv.parse_int(strings.trim_space(rest))
	if !ok do return false
	return len(raw) - (sep + 4) >= n
}

// Parses `ws://127.0.0.1:9222/devtools/page/ABC` into `(host, port, path)`.
cdp_parse_ws_url :: proc(url: string) -> (host: string, port: int, path: string, ok: bool) {
	u := url
	if strings.has_prefix(u, "ws://") {
		u = u[5:]
	} else if strings.has_prefix(u, "wss://") {
		u = u[6:]
	} else {
		return "", 0, "", false
	}
	slash := strings.index_byte(u, '/')
	host_port := slash >= 0 ? u[:slash] : u
	path = slash >= 0 ? u[slash:] : "/"

	colon := strings.last_index_byte(host_port, ':')
	if colon < 0 do return "", 0, "", false
	host = host_port[:colon]
	p, pok := strconv.parse_int(host_port[colon + 1:])
	if !pok || p <= 0 || p > 65535 do return "", 0, "", false
	return host, p, path, true
}

Cdp_Conn :: struct {
	sock:               net.TCP_Socket,
	next_id:            int,
	rx_buf:             [dynamic]u8,
	open:               bool,
	auto_dialog_armed:  bool,
	auto_dialog_accept: bool,
	auto_dialog_text:   string,
	last_dialog_type:   string,
	last_dialog_msg:    string,
}

cdp_connect :: proc(ws_url: string, timeout_ms := 1500) -> (conn: Cdp_Conn, ok: bool) {
	host, port, path, pok := cdp_parse_ws_url(ws_url)
	if !pok do return {}, false

	ep := net.Endpoint{address = net.IP4_Loopback, port = port}
	if host != "127.0.0.1" && host != "localhost" {
		if parsed, eok := net.parse_endpoint(fmt.tprintf("%s:%d", host, port)); eok {
			ep = parsed
		}
	}

	sock, derr := net.dial_tcp(ep)
	if derr != nil do return {}, false
	_ = net.set_option(sock, .Receive_Timeout, time.Duration(timeout_ms) * time.Millisecond)
	_ = net.set_option(sock, .Send_Timeout, time.Duration(timeout_ms) * time.Millisecond)

	nonce: [16]u8
	for i := 0; i < 16; i += 1 {
		nonce[i] = u8(rand.uint32() & 0xFF)
	}
	ws_key := base64.encode(nonce[:], allocator = context.temp_allocator)

	hs := fmt.tprintf(
		"GET %s HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n",
		path, host, port, ws_key,
	)
	if _, serr := net.send_tcp(sock, transmute([]u8)hs); serr != nil {
		net.close(sock)
		return {}, false
	}

	conn.sock = sock
	conn.next_id = 1
	conn.rx_buf = make([dynamic]u8, 0, 8192)

	tmp: [4096]u8
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if n <= 0 || rerr != nil {
			delete(conn.rx_buf)
			net.close(sock)
			return {}, false
		}
		append(&conn.rx_buf, ..tmp[:n])
		if sep := strings.index(string(conn.rx_buf[:]), "\r\n\r\n"); sep >= 0 {
			hdr := string(conn.rx_buf[:sep])
			if !strings.contains(hdr, " 101 ") {
				delete(conn.rx_buf)
				net.close(sock)
				return {}, false
			}
			rem := len(conn.rx_buf) - (sep + 4)
			if rem > 0 {
				copy(conn.rx_buf[:rem], conn.rx_buf[sep + 4:])
			}
			resize(&conn.rx_buf, rem)
			conn.open = true
			return conn, true
		}
	}
}

cdp_close :: proc(conn: ^Cdp_Conn) {
	if conn == nil do return
	if conn.open {
		net.close(conn.sock)
		conn.open = false
	}
	delete(conn.rx_buf)
	delete(conn.auto_dialog_text)
	delete(conn.last_dialog_type)
	delete(conn.last_dialog_msg)
	conn^ = {}
}

cdp_arm_dialog :: proc(conn: ^Cdp_Conn, accept: bool, prompt_text: string) {
	if conn == nil do return
	conn.auto_dialog_armed = true
	conn.auto_dialog_accept = accept
	delete(conn.auto_dialog_text)
	conn.auto_dialog_text = strings.clone(prompt_text)
}

// Sends a CDP command (`method`, raw JSON `params_json`) and waits for the matching `id` reply.
cdp_call :: proc(
	conn: ^Cdp_Conn,
	method: string,
	params_json := "{}",
	allocator := context.temp_allocator,
) -> (result_json: string, ok: bool) {
	if conn == nil || !conn.open do return "", false

	req_id := conn.next_id
	conn.next_id += 1

	msg := fmt.tprintf(`{{"id":%d,"method":"%s","params":%s}}`, req_id, method, len(params_json) > 0 ? params_json : "{}")
	mask_key := [4]u8{
		u8(rand.uint32() & 0xFF),
		u8(rand.uint32() & 0xFF),
		u8(rand.uint32() & 0xFF),
		u8(rand.uint32() & 0xFF),
	}
	frame_bytes := ws_encode_frame(.Text, transmute([]u8)msg, true, mask_key, context.temp_allocator)
	if _, serr := net.send_tcp(conn.sock, frame_bytes); serr != nil {
		return "", false
	}

	tmp: [16384]u8
	// Loop until the reply arrives or the socket's receive timeout fires; large
	// snapshots and async events can take many reads.
	for _ in 0 ..< 1_000_000 {
		// Try decoding buffered frames first
		for {
			f, consumed, decoded := ws_decode_frame(conn.rx_buf[:], context.temp_allocator)
			if !decoded do break

			rem := len(conn.rx_buf) - consumed
			if rem > 0 {
				copy(conn.rx_buf[:rem], conn.rx_buf[consumed:])
			}
			resize(&conn.rx_buf, rem)

			if f.opcode == .Ping {
				pong := ws_encode_frame(.Pong, f.payload, true, mask_key, context.temp_allocator)
				_, _ = net.send_tcp(conn.sock, pong)
				continue
			}
			if f.opcode == .Close {
				return "", false
			}
			if f.opcode != .Text do continue

			// Check if this JSON message matches our request ID (ignore async CDP events)
			val, perr := json.parse(f.payload, allocator = context.temp_allocator)
			if perr != .None do continue
			obj, is_obj := val.(json.Object)
			if !is_obj do continue
			if id_v, has_id := obj["id"]; has_id {
				got_id := -1
				if iv, ok_i := id_v.(json.Integer); ok_i {
					got_id = int(iv)
				} else if fv, ok_f := id_v.(json.Float); ok_f {
					got_id = int(fv)
				}
				if got_id == req_id {
					if _, has_err := obj["error"]; has_err {
						return "", false
					}
					return strings.clone(string(f.payload), allocator), true
				}
			} else if cdp_json_str(obj, "method") == "Page.javascriptDialogOpening" {
				if pv, has_p := obj["params"].(json.Object); has_p {
					delete(conn.last_dialog_type)
					delete(conn.last_dialog_msg)
					conn.last_dialog_type = strings.clone(cdp_json_str(pv, "type"))
					conn.last_dialog_msg = strings.clone(cdp_json_str(pv, "message"))
				}
				if conn.auto_dialog_armed {
					conn.auto_dialog_armed = false
					hid := conn.next_id
					conn.next_id += 1
					sb: strings.Builder
					strings.builder_init(&sb, context.temp_allocator)
					fmt.sbprintf(&sb, `{{"id":%d,"method":"Page.handleJavaScriptDialog","params":{{"accept":%s`, hid, conn.auto_dialog_accept ? "true" : "false")
					if len(conn.auto_dialog_text) > 0 {
						strings.write_string(&sb, `,"promptText":`)
						write_json_string(&sb, conn.auto_dialog_text)
					}
					strings.write_string(&sb, `}}`)
					hbytes := ws_encode_frame(.Text, transmute([]u8)strings.to_string(sb), true, mask_key, context.temp_allocator)
					_, _ = net.send_tcp(conn.sock, hbytes)
				}
			}
		}

		n, rerr := net.recv_tcp(conn.sock, tmp[:])
		if n <= 0 || rerr != nil do break
		append(&conn.rx_buf, ..tmp[:n])
	}
	return "", false
}

// ── Chrome Tab Discovery & CDP AX Tree Parsing ───────────────────────────────

cdp_list_tabs :: proc(
	port := 0,
	allocator := context.temp_allocator,
) -> [dynamic]Surface_Info {
	out := make([dynamic]Surface_Info, 0, 16, allocator)
	p := port > 0 ? port : cdp_resolve_port()
	body, _, ok := cdp_http_request("127.0.0.1", p, "GET", "/json/list", "", "", 300, context.temp_allocator)
	if !ok || len(body) == 0 do return out

	val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if perr != .None do return out
	arr, is_arr := val.(json.Array)
	if !is_arr do return out

	for item in arr {
		obj, is_obj := item.(json.Object)
		if !is_obj do continue
		t_type := cdp_json_str(obj, "type")
		if t_type != "page" do continue
		ws := cdp_json_str(obj, "webSocketDebuggerUrl")
		if len(ws) == 0 do continue
		tid := cdp_json_str(obj, "id")
		if len(tid) > 12 do tid = tid[:12]

		append(&out, Surface_Info{
			id         = fmt.aprintf("tab:%s", tid, allocator = allocator),
			kind       = .Browser_Tab,
			title      = strings.clone(cdp_json_str(obj, "title"), allocator),
			app_or_url = strings.clone(cdp_json_str(obj, "url"), allocator),
			ws_url     = strings.clone(ws, allocator),
		})
	}
	return out
}

cdp_spawn_tab :: proc(url := "about:blank", port := 0, allocator := context.temp_allocator) -> (Surface_Info, bool) {
	p := port > 0 ? port : cdp_resolve_port()
	path := fmt.tprintf("/json/new?%s", len(url) > 0 ? url : "about:blank")
	body, _, ok := cdp_http_request("127.0.0.1", p, "PUT", path, "", "", 1000, context.temp_allocator)
	if !ok {
		body, _, ok = cdp_http_request("127.0.0.1", p, "GET", path, "", "", 1000, context.temp_allocator)
	}
	if !ok || len(body) == 0 do return {}, false

	val, perr := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if perr != .None do return {}, false
	obj, is_obj := val.(json.Object)
	if !is_obj do return {}, false
	ws := cdp_json_str(obj, "webSocketDebuggerUrl")
	if len(ws) == 0 do return {}, false
	tid := cdp_json_str(obj, "id")
	if len(tid) > 12 do tid = tid[:12]
	return Surface_Info{
		id         = fmt.aprintf("tab:%s", tid, allocator = allocator),
		kind       = .Browser_Tab,
		title      = strings.clone(cdp_json_str(obj, "title"), allocator),
		app_or_url = strings.clone(cdp_json_str(obj, "url"), allocator),
		ws_url     = strings.clone(ws, allocator),
	}, true
}

cdp_map_ax_role :: proc(role: string) -> Node_Role {
	switch role {
	case "button", "PopUpButton", "ToggleButton":
		return .Button
	case "link":
		return .Link
	case "textbox", "searchbox", "TextField", "spinbutton":
		return .Text_Field
	case "checkbox", "switch", "radio":
		return .Checkbox
	case "combobox", "listbox", "MenuListPopup":
		return .Select
	case "tab":
		return .Tab
	case "menuitem", "menuitemcheckbox", "menuitemradio", "option":
		return .Menu_Item
	case "image", "img":
		return .Image
	case "StaticText", "heading":
		return .Static_Text
	}
	return .Generic
}

cdp_json_str :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key]
	if !ok do return ""
	if s, is_s := v.(json.String); is_s do return s
	return ""
}

cdp_ax_val_str :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key]
	if !ok do return ""
	sub, is_sub := v.(json.Object)
	if !is_sub do return ""
	return cdp_json_str(sub, "value")
}

// Parses a CDP `Accessibility.getFullAXTree` JSON response into normalized `[]Ui_Node`.
// Pure function so it is heavily unit-tested without needing a live Chrome instance.
cdp_parse_ax_tree_json :: proc(
	raw_json: string,
	allocator := context.temp_allocator,
) -> [dynamic]Ui_Node {
	out := make([dynamic]Ui_Node, 0, 64, allocator)
	val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if perr != .None do return out
	root, is_obj := val.(json.Object)
	if !is_obj do return out

	target := root
	if res, has_r := root["result"]; has_r {
		if robj, ok_r := res.(json.Object); ok_r {
			target = robj
		}
	}
	nodes_v, has_n := target["nodes"]
	if !has_n do return out
	arr, is_arr := nodes_v.(json.Array)
	if !is_arr do return out

	for item, idx in arr {
		nobj, ok_n := item.(json.Object)
		if !ok_n do continue
		if ign, has_i := nobj["ignored"]; has_i {
			if b, ok_b := ign.(json.Boolean); ok_b && b do continue
		}

		role_str := cdp_ax_val_str(nobj, "role")
		role := cdp_map_ax_role(role_str)
		label := cdp_ax_val_str(nobj, "name")
		value := cdp_ax_val_str(nobj, "value")

		flags := Node_Flags{.Enabled}
		if role == .Text_Field {
			flags += {.Editable, .Focusable}
		} else if role == .Button || role == .Link || role == .Checkbox || role == .Select || role == .Tab {
			flags += {.Focusable}
		}

		if props_v, has_p := nobj["properties"]; has_p {
			if parr, ok_pa := props_v.(json.Array); ok_pa {
				for p_item in parr {
					pobj, ok_po := p_item.(json.Object)
					if !ok_po do continue
					pname := cdp_json_str(pobj, "name")
					if pv, has_pv := pobj["value"]; has_pv {
						if pvobj, ok_pvo := pv.(json.Object); ok_pvo {
							if bv, ok_bv := pvobj["value"].(json.Boolean); ok_bv {
								switch pname {
								case "focused":   if bv do flags += {.Focused}
								case "focusable": if bv do flags += {.Focusable}
								case "disabled":  if bv do flags -= {.Enabled}
								case "checked":   if bv do flags += {.Checked}
								case "editable":  if bv do flags += {.Editable}
								}
							}
						}
					}
				}
			}
		}

		native_id := u64(idx + 1)
		if bid, has_bid := nobj["backendDOMNodeId"]; has_bid {
			if iv, ok_i := bid.(json.Integer); ok_i {
				native_id = u64(iv)
			} else if fv, ok_f := bid.(json.Float); ok_f {
				native_id = u64(fv)
			}
		}

		append(&out, Ui_Node{
			role      = role,
			flags     = flags,
			label     = strings.clone(label, allocator),
			value     = strings.clone(value, allocator),
			native_id = native_id,
			bounds    = Rect{0.05, f32(idx % 40) * 0.024, 0.2, 0.022},
		})
	}
	return out
}

// Observes a live Chrome tab over CDP using Accessibility.getFullAXTree (zero focus steal).
cdp_observe_tab :: proc(
	ws_url: string,
	allocator := context.temp_allocator,
) -> (nodes: [dynamic]Ui_Node, ok: bool) {
	conn, cok := cdp_connect(ws_url, 1500)
	if !cok do return nil, false
	defer cdp_close(&conn)

	raw, rok := cdp_call(&conn, "Accessibility.getFullAXTree", `{"depth":8}`, context.temp_allocator)
	if !rok do return nil, false
	return cdp_parse_ax_tree_json(raw, allocator), true
}

// Executes a single action inside a background Chrome tab via CDP (zero focus steal)
// and updates the in-tab Shadow-DOM agent cursor overlay.
cdp_exec_action :: proc(
	ws_url: string,
	ev: ^Motion_Event,
	act: Action,
	node: ^Ui_Node,
) -> (ok: bool, err_msg: string) {
	conn, cok := cdp_connect(ws_url, 1500)
	if !cok do return false, "failed to connect to Chrome tab CDP socket"
	defer cdp_close(&conn)

	// Inject lightweight Shadow-DOM spring cursor animation in this specific tab (GPU CSS transitions, 0% idle CPU)
	cdp_inject_cursor_motion(&conn, ev)

	switch a in act {
	case Act_Click:
		if node != nil && node.native_id > 0 {
			if box_raw, bok := cdp_call(&conn, "DOM.getBoxModel", fmt.tprintf(`{{"backendNodeId":%d}}`, node.native_id)); bok {
				if cx, cy, hok := cdp_parse_box_center(box_raw); hok {
					btn := a.right ? "right" : "left"
					clicks := a.double ? 2 : 1
					_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, cx, cy))
					_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"%s","clickCount":%d}}`, cx, cy, btn, clicks))
					_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"%s","clickCount":%d}}`, cx, cy, btn, clicks))
					return true, ""
				}
			}
			// Fallback: DOM.resolveNode -> Runtime click
			if res_raw, rok := cdp_call(&conn, "DOM.resolveNode", fmt.tprintf(`{{"backendNodeId":%d}}`, node.native_id)); rok {
				if oid, o_ok := cdp_extract_object_id(res_raw); o_ok {
					_, _ = cdp_call(&conn, "Runtime.callFunctionOn", fmt.tprintf(`{{"objectId":"%s","functionDeclaration":"function(){{ this.scrollIntoView({{block:'center'}}); this.click(); }}"}}`, oid))
					return true, ""
				}
			}
		}
		// Raw normalized coordinate click (assumes 1280x800 if layout metrics unavailable)
		cx := a.x * 1280.0
		cy := a.y * 800.0
		_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"left","clickCount":1}}`, cx, cy))
		_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"left","clickCount":1}}`, cx, cy))
		return true, ""

	case Act_Fill:
		if node != nil && node.native_id > 0 {
			if res_raw, rok := cdp_call(&conn, "DOM.resolveNode", fmt.tprintf(`{{"backendNodeId":%d}}`, node.native_id)); rok {
				if oid, o_ok := cdp_extract_object_id(res_raw); o_ok {
					mode_s := "replace"
					switch a.mode {
					case .Replace: mode_s = "replace"
					case .Insert:  mode_s = "insert"
					case .Start:   mode_s = "start"
					case .End:     mode_s = "end"
					}
					sb: strings.Builder
					strings.builder_init(&sb, context.temp_allocator)
					strings.write_string(&sb, `{"objectId":`)
					write_json_string(&sb, oid)
					strings.write_string(&sb, `,"functionDeclaration":"function(val, mode){ if (mode === 'replace') { this.focus(); if ('value' in this) { const proto = Object.getPrototypeOf(this); const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set; if (setter) setter.call(this, val); else this.value = val; } else { this.textContent = val; } this.dispatchEvent(new Event('input', {bubbles:true})); this.dispatchEvent(new Event('change', {bubbles:true})); return; } if ('value' in this) { if (document.activeElement !== this) this.focus(); const n = this.value.length; const s = mode === 'start' ? 0 : (mode === 'end' ? n : (this.selectionStart ?? n)); const e = mode === 'start' ? 0 : (mode === 'end' ? n : (this.selectionEnd ?? n)); const next = this.value.slice(0, s) + val + this.value.slice(e); const proto = Object.getPrototypeOf(this); const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set; if (setter) setter.call(this, next); else this.value = next; try { this.setSelectionRange(s + val.length, s + val.length); } catch {} this.dispatchEvent(new Event('input', {bubbles:true})); this.dispatchEvent(new Event('change', {bubbles:true})); return; } if (this.isContentEditable) { const inside = document.activeElement === this || (document.activeElement && this.contains(document.activeElement)); if (!inside) this.focus(); const sl = window.getSelection(); if (sl && !(mode === 'insert' && sl.rangeCount > 0 && sl.anchorNode && this.contains(sl.anchorNode))) { const r = document.createRange(); r.selectNodeContents(this); r.collapse(mode === 'start'); sl.removeAllRanges(); sl.addRange(r); } if (val) document.execCommand('insertText', false, val); } }","arguments":[{"value":`)
					write_json_string(&sb, a.text)
					strings.write_string(&sb, `},{"value":`)
					write_json_string(&sb, mode_s)
					strings.write_string(&sb, `}]}`)
					_, _ = cdp_call(&conn, "Runtime.callFunctionOn", strings.to_string(sb))
					if a.submit {
						_, _ = cdp_call(&conn, "Input.dispatchKeyEvent", `{"type":"keyDown","key":"Enter","code":"Enter","windowsVirtualKeyCode":13}`)
						_, _ = cdp_call(&conn, "Input.dispatchKeyEvent", `{"type":"keyUp","key":"Enter","code":"Enter","windowsVirtualKeyCode":13}`)
					}
					return true, ""
				}
			}
		}
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"text":`)
		write_json_string(&sb, a.text)
		strings.write_byte(&sb, '}')
		_, _ = cdp_call(&conn, "Input.insertText", strings.to_string(sb))
		return true, ""

	case Act_Key:
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"type":"keyDown","key":`)
		write_json_string(&sb, a.key)
		fmt.sbprintf(&sb, `,"modifiers":%d}}`, a.mods)
		_, _ = cdp_call(&conn, "Input.dispatchKeyEvent", strings.to_string(sb))
		sb2: strings.Builder
		strings.builder_init(&sb2, context.temp_allocator)
		strings.write_string(&sb2, `{"type":"keyUp","key":`)
		write_json_string(&sb2, a.key)
		fmt.sbprintf(&sb2, `,"modifiers":%d}}`, a.mods)
		_, _ = cdp_call(&conn, "Input.dispatchKeyEvent", strings.to_string(sb2))
		return true, ""

	case Act_Scroll:
		_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(
			`{{"type":"mouseWheel","x":640,"y":400,"deltaX":%.1f,"deltaY":%.1f}}`, a.dx, a.dy,
		))
		return true, ""

	case Act_Swipe:
		dy := (a.y0 - a.y1) * 800.0
		dx := (a.x0 - a.x1) * 1280.0
		_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(
			`{{"type":"mouseWheel","x":640,"y":400,"deltaX":%.1f,"deltaY":%.1f}}`, dx, dy,
		))
		return true, ""

	case Act_Gesture:
		px := (a.has_xy ? f64(a.x) : 0.5) * 1280.0
		py := (a.has_xy ? f64(a.y) : 0.5) * 800.0
		switch a.gesture {
		case .Pinch, .Smart_Zoom:
			delta := a.gesture == .Smart_Zoom ? 0.5 : a.value
			sf := clamp(1.0 + delta, 0.1, 10.0)
			if _, ok_p := cdp_call(&conn, "Input.synthesizePinchGesture", fmt.tprintf(
				`{{"x":%.1f,"y":%.1f,"scaleFactor":%.4f,"relativeSpeed":800,"gestureSourceType":"default"}}`,
				px, py, sf,
			)); !ok_p {
				_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(
					`{{"type":"mouseWheel","x":%.1f,"y":%.1f,"deltaX":0,"deltaY":%.2f,"modifiers":2}}`,
					px, py, -delta * 240.0,
				))
			}
		case .Pan, .Swipe:
			_, _ = cdp_call(&conn, "Input.dispatchMouseEvent", fmt.tprintf(
				`{{"type":"mouseWheel","x":%.1f,"y":%.1f,"deltaX":%.2f,"deltaY":%.2f}}`,
				px, py, a.dx, a.dy,
			))
		case .Rotate:
		}
		return true, ""

	case Act_Goto:
		return false, "goto needs the agent browser"

	case Act_Wait_Idle:
		ms := a.timeout_ms > 0 ? min(a.timeout_ms, u16(1000)) : u16(50)
		time.sleep(time.Duration(ms) * time.Millisecond)
		return true, ""

	case Act_Drag, Act_Hover, Act_Clear, Act_Select, Act_Scroll_To, Act_Scroll_To_Top, Act_Harvest_List, Act_Patch_Text, Act_Menu, Act_Upload, Act_Dialog, Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
		return true, ""
	}
	return false, "unsupported action"
}

@(private = "file")
cdp_parse_box_center :: proc(raw_json: string) -> (cx, cy: f32, ok: bool) {
	val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if perr != .None do return 0, 0, false
	root, is_obj := val.(json.Object)
	if !is_obj do return 0, 0, false
	res, ok_r := root["result"].(json.Object)
	if !ok_r do return 0, 0, false
	model, ok_m := res["model"].(json.Object)
	if !ok_m do return 0, 0, false
	quad, ok_q := model["content"].(json.Array)
	if !ok_q || len(quad) < 8 do return 0, 0, false

	num :: proc(v: json.Value) -> f32 {
		if f, ok := v.(json.Float); ok do return f32(f)
		if i, ok := v.(json.Integer); ok do return f32(i)
		return 0
	}
	cx = (num(quad[0]) + num(quad[2]) + num(quad[4]) + num(quad[6])) * 0.25
	cy = (num(quad[1]) + num(quad[3]) + num(quad[5]) + num(quad[7])) * 0.25
	return cx, cy, true
}

@(private = "file")
cdp_extract_object_id :: proc(raw_json: string) -> (string, bool) {
	val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if perr != .None do return "", false
	root, is_obj := val.(json.Object)
	if !is_obj do return "", false
	res, ok_r := root["result"].(json.Object)
	if !ok_r do return "", false
	obj, ok_o := res["object"].(json.Object)
	if !ok_o do return "", false
	oid := cdp_json_str(obj, "objectId")
	return oid, len(oid) > 0
}

// Injects a tiny, GPU-composited Shadow-DOM multiplayer agent cursor inside the
// specific Chrome tab — smooth CSS spring glide + click ripple + auto-fade idle (0% CPU).
cdp_inject_cursor_motion :: proc(conn: ^Cdp_Conn, ev: ^Motion_Event) {
	if conn == nil || ev == nil do return
	r := (ev.rgba >> 24) & 0xFF
	g := (ev.rgba >> 16) & 0xFF
	b := (ev.rgba >> 8) & 0xFF
	is_click := ev.kind == .Click || ev.kind == .Fill
	mode := "arrow"
	if ev.kind == .Fill do mode = "typing"
	else if ev.kind == .Drag || ev.kind == .Swipe do mode = "grab"

	head := fmt.tprintf(
		"const __r=%d,__g=%d,__b=%d,__nx=%.4f,__ny=%.4f,__ck=%s,__md=%q,__tx=%.4f,__ty=%.4f,__tw=%.4f,__th=%.4f,__lbl=",
		r, g, b, ev.to_x, ev.to_y, is_click ? "true" : "false", mode,
		ev.target.x, ev.target.y, ev.target.w, ev.target.h,
	)
	body :: `;(() => {
		let host = document.getElementById('__diri_cua_cursor');
		if (!host) {
			host = document.createElement('div');
			host.id = '__diri_cua_cursor';
			host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';
			host.setAttribute('aria-hidden', 'true');
			const sh = host.attachShadow({mode:'open'});
			sh.innerHTML = '<style>' +
				'@keyframes dblink{0%,100%{opacity:1}50%{opacity:.28}}' +
				'.wrap{position:fixed;inset:0;opacity:1}' +
				'.p{position:fixed;top:0;left:0;will-change:transform;display:flex;align-items:flex-start;gap:4px}' +
				'.ic{position:relative;width:18px;height:22px}' +
				'.ar,.ib,.gb{position:absolute;top:0;left:0;filter:drop-shadow(0 1px 2px rgba(0,0,0,.32));transition:transform 160ms cubic-bezier(.22,1,.36,1),opacity 160ms ease}' +
				'.ar{transform-origin:1px 1px}.ib{opacity:0;transform:scale(.65);transform-origin:6px 10px}.gb{opacity:0;transform:scale(.65);transform-origin:9px 9px}' +
				'.p.typing .ar,.p.grab .ar{opacity:0;transform:scale(.55)}' +
				'.p.typing .ib{opacity:1;transform:scale(1);animation:dblink 1.05s ease-in-out .22s infinite}' +
				'.p.grab .gb{opacity:1;transform:scale(1)}' +
				'.pill{font:600 10.5px/1.2 -apple-system,system-ui,sans-serif;color:#fff;padding:2px 6px;border-radius:4px;margin-top:15px;white-space:nowrap}' +
				'.pill:empty{display:none}' +
				'.ring{position:fixed;width:28px;height:28px;margin:-14px 0 0 -14px;border-radius:999px;border:2px solid currentColor;opacity:0;pointer-events:none}' +
				'.box{position:fixed;border:1.5px solid currentColor;border-radius:5px;opacity:0;pointer-events:none}' +
				'.arc{position:fixed;inset:0;width:100vw;height:100vh;overflow:visible}' +
				'</style>' +
				'<div class="wrap">' +
				'<div class="box"></div>' +
				'<svg class="arc"><path fill="none" stroke-width="1.5" stroke-linecap="round" opacity="0"/></svg>' +
				'<div class="ring"></div>' +
				'<div class="p"><span class="ic">' +
				'<svg class="ar" width="16" height="22" viewBox="0 0 16 22"><path d="M1 1v17l4.2-3.8L8 20.6l2.7-1.2L8 13.2h5.6L1 1z" fill="currentColor" stroke="#fff" stroke-width="1.4" stroke-linejoin="round"/></svg>' +
				'<svg class="ib" width="12" height="20" viewBox="0 0 12 20"><path d="M1.5 1.5h9v1.8H6.9v13.4h3.6v1.8h-9v-1.8h3.6V3.3H1.5V1.5z" fill="currentColor" stroke="#fff" stroke-width="1.2" stroke-linejoin="round"/></svg>' +
				'<svg class="gb" width="18" height="18" viewBox="0 0 18 18"><path d="M4.6 8.2V5.3a1.25 1.25 0 0 1 2.5 0v1.6h.3V4.5a1.25 1.25 0 0 1 2.5 0v2.4h.3V5.1a1.25 1.25 0 0 1 2.5 0v2.1h.3V6.3a1.15 1.15 0 0 1 2.3 0v4.9c0 3-2 5.2-5 5.2H7.9c-2.2 0-3.7-1.3-4.6-3.3l-1.5-3.2a1.15 1.15 0 0 1 2-1.1l.8 1.2V8.2z" fill="currentColor" stroke="#fff" stroke-width="1.35" stroke-linejoin="round"/></svg>' +
				'</span><span class="pill"></span></div></div>';
			host.__pos = null;
			document.documentElement.appendChild(host);
		}
		const sh = host.shadowRoot;
		const wrap = sh.querySelector('.wrap'), p = sh.querySelector('.p'), ar = sh.querySelector('.ar');
		const pill = sh.querySelector('.pill'), ring = sh.querySelector('.ring'), box = sh.querySelector('.box'), arcPath = sh.querySelector('.arc path');
		const col = 'rgb(' + __r + ',' + __g + ',' + __b + ')';
		const vw = window.innerWidth || 1280, vh = window.innerHeight || 900;
		const x = Math.round(vw * __nx), y = Math.round(vh * __ny);
		p.style.color = col; pill.style.background = col; pill.textContent = __lbl || '';
		const prev = host.__pos;
		host.__pos = { x, y };
		wrap.getAnimations().forEach((a) => a.cancel());
		wrap.animate([{ opacity: 1, offset: 0 }, { opacity: 1, offset: 0.995 }, { opacity: 0, offset: 1 }], { duration: 180000, fill: 'forwards' });
		let dur = 0;
		if (!prev) {
			p.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
		} else {
			const dx = x - prev.x, dy = y - prev.y, d = Math.hypot(dx, dy);
			if (d < 4) {
				p.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
			} else {
				dur = Math.max(110, Math.min(240, Math.round(95 + 42 * Math.log2(d / 24 + 1))));
				const ux = dx / d, uy = dy / d, nxv = -uy, nyv = ux;
				const side = nyv > 0.15 ? -1 : 1;
				const bow = Math.min(d * 0.15, 72) * side;
				const c1x = prev.x + ux * d * 0.26 + nxv * bow, c1y = prev.y + uy * d * 0.26 + nyv * bow;
				const c2x = x - ux * d * 0.22 + nxv * bow * 0.72, c2y = y - uy * d * 0.22 + nyv * bow * 0.72;
				const frames = [];
				for (let i = 0; i <= 16; i++) {
					const t = i / 16, s = t * t * t * (10 + t * (-15 + 6 * t)), inv = 1 - s;
					const px = inv * inv * inv * prev.x + 3 * inv * inv * s * c1x + 3 * inv * s * s * c2x + s * s * s * x;
					const py = inv * inv * inv * prev.y + 3 * inv * inv * s * c1y + 3 * inv * s * s * c2y + s * s * s * y;
					frames.push({ transform: 'translate3d(' + px.toFixed(1) + 'px,' + py.toFixed(1) + 'px,0)' });
				}
				p.getAnimations().forEach((a) => a.cancel());
				p.animate(frames, { duration: dur, fill: 'forwards' });
				p.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
				if (d > 28) {
					arcPath.setAttribute('d', 'M' + prev.x.toFixed(1) + ',' + prev.y.toFixed(1) + ' C' + c1x.toFixed(1) + ',' + c1y.toFixed(1) + ' ' + c2x.toFixed(1) + ',' + c2y.toFixed(1) + ' ' + x.toFixed(1) + ',' + y.toFixed(1));
					arcPath.setAttribute('stroke', col);
					arcPath.getAnimations().forEach((a) => a.cancel());
					arcPath.animate([{ opacity: 0.30 }, { opacity: 0 }], { duration: dur + 160, easing: 'ease-out', fill: 'forwards' });
				}
			}
		}
		// Morph Arrow -> I-beam on arrival for typing, immediately on lift-off for arrow/grab.
		const morphDelay = __md === 'typing' ? Math.round(dur * 0.70) : 0;
		for (const ic of sh.querySelectorAll('.ar,.ib,.gb')) ic.style.transitionDelay = morphDelay + 'ms';
		p.classList.toggle('typing', __md === 'typing');
		p.classList.toggle('grab', __md === 'grab');
		if (__ck) {
			const hitDelay = Math.round(dur * 0.88);
			ar.animate([{ transform: 'scale(1)' }, { transform: 'scale(0.88)', offset: 0.35 }, { transform: 'scale(1)' }], { duration: 190, delay: hitDelay });
			ring.style.color = col; ring.style.left = x + 'px'; ring.style.top = y + 'px';
			ring.animate([{ opacity: 0.85, transform: 'scale(.3)' }, { opacity: 0, transform: 'scale(1.38)' }], { duration: 280, delay: hitDelay, easing: 'ease-out' });
		}
		if (__tw > 0.001 && __th > 0.001) {
			box.style.color = col;
			box.style.left = Math.round(__tx * vw - 2) + 'px';
			box.style.top = Math.round(__ty * vh - 2) + 'px';
			box.style.width = Math.round(__tw * vw + 4) + 'px';
			box.style.height = Math.round(__th * vh + 4) + 'px';
			box.animate([{ opacity: 0.68 }, { opacity: 0 }], { duration: 550, easing: 'ease-in' });
		}
	})()`

	pill_lbl := (len(ev.agent_name) == 0 || ev.agent_name == DEFAULT_AGENT_ID) ? ext_label() : ev.agent_name
	expr_sb: strings.Builder
	strings.builder_init(&expr_sb, context.temp_allocator)
	strings.write_string(&expr_sb, "(() => {")
	strings.write_string(&expr_sb, head)
	write_json_string(&expr_sb, pill_lbl)
	strings.write_string(&expr_sb, body)
	strings.write_string(&expr_sb, "})()")
	expr := strings.to_string(expr_sb)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"expression":`)
	write_json_string(&sb, expr)
	strings.write_string(&sb, `,"silent":true}`)
	_, _ = cdp_call(conn, "Runtime.evaluate", strings.to_string(sb))
}
