package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PUBLIC OSS CLIENT SEAM FOR OPTIONAL `diri-reflex` SIDECAR (AGPL-3.0)
//
// Communicates strictly across an OS-process IPC boundary (JSON-RPC 2.0 over
// `~/.diri-odin/reflex.sock`). Contains zero proprietary Metal, CoreML, or
// model code. Compiled to a no-op on Windows, Linux, and Intel Macs, and falls
// back cleanly on Apple Silicon Macs when `diri-reflex` is not installed.
// ═════════════════════════════════════════════════════════════════════════════

REFLEX_SIDECAR_SOCKET_REL :: ".diri-odin/reflex.sock"
REFLEX_SIDECAR_BIN_REL    :: ".diri-odin/bin/diri-reflex"
REFLEX_IDLE_UNLOAD_S      :: "300"
REFLEX_MAX_CLIENT_WIDS    :: 8

@(private = "file")
g_reflex_open_wids: [REFLEX_MAX_CLIENT_WIDS]u32

@(private = "file")
g_reflex_wait_init_done: bool = false

reflex_sidecar_supported :: proc() -> bool {
	return ODIN_OS == .Darwin && ODIN_ARCH == .arm64
}

reflex_sidecar_socket_path :: proc(allocator := context.temp_allocator) -> string {
	if env := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := cua_home_dir(context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/%s", home, REFLEX_SIDECAR_SOCKET_REL, allocator = allocator)
}

@(private = "file")
reflex_wid_tracked :: proc(wid: u32) -> bool {
	if wid == 0 do return false
	for w in g_reflex_open_wids {
		if w == wid do return true
	}
	return false
}

@(private = "file")
reflex_wid_track :: proc(wid: u32) {
	if wid == 0 || reflex_wid_tracked(wid) do return
	for i in 0 ..< REFLEX_MAX_CLIENT_WIDS {
		if g_reflex_open_wids[i] == 0 {
			g_reflex_open_wids[i] = wid
			return
		}
	}
	// Evict oldest slot locally (daemon manages true LRU).
	for i in 0 ..< REFLEX_MAX_CLIENT_WIDS - 1 {
		g_reflex_open_wids[i] = g_reflex_open_wids[i + 1]
	}
	g_reflex_open_wids[REFLEX_MAX_CLIENT_WIDS - 1] = wid
}

@(private = "file")
reflex_wid_untrack :: proc(wid: u32) {
	if wid == 0 {
		g_reflex_open_wids = {}
		return
	}
	for i in 0 ..< REFLEX_MAX_CLIENT_WIDS {
		if g_reflex_open_wids[i] == wid {
			g_reflex_open_wids[i] = 0
		}
	}
}

reflex_sidecar_binary_installed :: proc() -> (string, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", false
	} else {
		if env := os.get_env("DIRI_REFLEX_BIN", context.temp_allocator); len(env) > 0 {
			if os.exists(env) do return strings.clone(env, context.temp_allocator), true
		}
		home := cua_home_dir(context.temp_allocator)
		if len(home) > 0 {
			cand := fmt.tprintf("%s/%s", home, REFLEX_SIDECAR_BIN_REL)
			if os.exists(cand) do return cand, true
		}
		// Check sibling bundled path (e.g. Contents/Resources/cua/diri-reflex next to diri-cua).
		if len(os.args) > 0 {
			exe := os.args[0]
			if slash := strings.last_index_byte(exe, '/'); slash > 0 {
				cand := fmt.tprintf("%s/diri-reflex", exe[:slash])
				if os.exists(cand) do return cand, true
			}
		}
		return "", false
	}
}

// Fast non-spawning check: true when the Reflex Unix socket is already present.
reflex_sidecar_daemon_listening :: proc() -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		sock_path := reflex_sidecar_socket_path(context.temp_allocator)
		return len(sock_path) > 0 && os.exists(sock_path)
	}
}

// Ensures the warm daemon is listening for passive Metal wait_change / delta OCR acceleration,
// attempting a spawn at most once per process when the binary is installed.
reflex_sidecar_ready_for_wait :: proc() -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if reflex_sidecar_daemon_listening() do return true
		if g_reflex_wait_init_done do return false
		g_reflex_wait_init_done = true
		if _, found := reflex_sidecar_binary_installed(); !found do return false
		return reflex_sidecar_ensure_daemon()
	}
}

// Sends a single JSON-RPC 2.0 request to the `diri-reflex` Unix socket daemon.
// Returns `("", false)` gracefully when the sidecar is not installed or running.
reflex_sidecar_rpc_call :: proc(
	method: string,
	params_json := "{}",
	allocator := context.temp_allocator,
) -> (string, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", false
	} else {
		sock_path := reflex_sidecar_socket_path(context.temp_allocator)
		if len(sock_path) == 0 || !os.exists(sock_path) do return "", false

		p := strings.trim_space(params_json)
		if len(p) == 0 do p = "{}"
		req := fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"%s","params":%s}}` + "\n", method, p)
		return reflex_sidecar_exchange_line(sock_path, req, allocator)
	}
}

@(private = "file")
reflex_parse_result_obj :: proc(resp: string) -> (json.Object, bool) {
	if len(resp) == 0 do return nil, false
	parsed, perr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	if perr != .None do return nil, false
	root, is_obj := parsed.(json.Object)
	if !is_obj do return nil, false
	res_v, has_res := root["result"]
	if !has_res do return nil, false
	res, is_res := res_v.(json.Object)
	if !is_res do return nil, false
	return res, true
}

@(private = "file")
reflex_parse_box :: proc(res: json.Object) -> Rect {
	bv, has_b := res["box"]
	if !has_b do return {}
	arr, is_arr := bv.(json.Array)
	if !is_arr || len(arr) != 4 do return {}
	vals: [4]f32
	for i in 0 ..< 4 {
		#partial switch item in arr[i] {
		case json.Float:   vals[i] = f32(item)
		case json.Integer: vals[i] = f32(item)
		}
	}
	if vals[2] <= 0.001 || vals[3] <= 0.001 do return {}
	return Rect{x = vals[0], y = vals[1], w = vals[2], h = vals[3]}
}

// Ensures the persistent warm `diri-reflex daemon` is listening on the Unix socket.
// Instant no-op (`false`) on non-Apple-Silicon hosts or when `diri-reflex` is not installed.
reflex_sidecar_ensure_daemon :: proc() -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if resp, ok := reflex_sidecar_rpc_call("reflex.ping", "{}", context.temp_allocator); ok && len(resp) > 0 {
			return true
		}
		bin, found := reflex_sidecar_binary_installed()
		if !found do return false
		sock_path := reflex_sidecar_socket_path(context.temp_allocator)
		if len(sock_path) == 0 do return false
		if !reflex_sidecar_spawn_daemon(bin, sock_path) do return false

		for _ in 0 ..< 30 {
			time.sleep(50 * time.Millisecond)
			if resp, ok := reflex_sidecar_rpc_call("reflex.ping", "{}", context.temp_allocator); ok && len(resp) > 0 {
				return true
			}
		}
		return false
	}
}

// Opens (or reuses) a live 120 Hz SCStream session on `window_id` inside the warm daemon.
// Supports up to 8 concurrent parallel windows (v0.3.0+).
reflex_sidecar_session_open :: proc(window_id: u32, pid: i32) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if window_id == 0 do return false
		if reflex_wid_tracked(window_id) && reflex_sidecar_daemon_listening() {
			return true
		}
		if !reflex_sidecar_ensure_daemon() do return false
		params := fmt.tprintf(`{{"window_id":%d,"pid":%d}}`, window_id, pid)
		resp, rok := reflex_sidecar_rpc_call("reflex.session_open", params, context.temp_allocator)
		if !rok do return false
		res, ok := reflex_parse_result_obj(resp)
		if !ok || !jbool(res, "ok", false) do return false
		reflex_wid_track(window_id)
		return true
	}
}

// Closes one specific `window_id` session (keeping other parallel windows untouched),
// or all locally tracked sessions when `window_id == 0`.
reflex_sidecar_session_close_wid :: proc(window_id: u32) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return
	} else {
		if window_id != 0 {
			if !reflex_wid_tracked(window_id) do return
			reflex_wid_untrack(window_id)
			params := fmt.tprintf(`{{"window_id":%d}}`, window_id)
			_, _ = reflex_sidecar_rpc_call("reflex.session_close", params, context.temp_allocator)
			return
		}
		any_open := false
		for w in g_reflex_open_wids {
			if w != 0 {
				any_open = true
				params := fmt.tprintf(`{{"window_id":%d}}`, w)
				_, _ = reflex_sidecar_rpc_call("reflex.session_close", params, context.temp_allocator)
			}
		}
		if any_open do g_reflex_open_wids = {}
	}
}

reflex_sidecar_session_close :: proc() {
	reflex_sidecar_session_close_wid(0)
}

// Sends a lock-free <1 ms mid-flight abort interrupt to the daemon for `window_id` (0 = all).
reflex_sidecar_abort :: proc(window_id: u32 = 0) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if !reflex_sidecar_daemon_listening() do return false
		params := fmt.tprintf(`{{"window_id":%d}}`, window_id)
		_, ok := reflex_sidecar_rpc_call("reflex.abort", params, context.temp_allocator)
		return ok
	}
}

// Pre-warms a window's 120 Hz SCStream, hot OCR delta cache, and optional ANE prompt embeddings.
reflex_sidecar_prewarm :: proc(window_id: u32, pid: i32, warm_ocr := true) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if window_id == 0 || !reflex_sidecar_ready_for_wait() do return false
		params := fmt.tprintf(`{{"window_id":%d,"pid":%d,"ocr":%s}}`, window_id, pid, warm_ocr ? "true" : "false")
		resp, rok := reflex_sidecar_rpc_call("reflex.prewarm", params, context.temp_allocator)
		if !rok do return false
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return false
		reflex_wid_track(window_id)
		return true
	}
}

// Visually locates `prompt` inside `window_id` using ANE + Metal Sobel sub-pixel control snapping.
// Returns normalized (x, y), optional snapped bounding box, and ok.
reflex_sidecar_locate_box :: proc(
	window_id: u32,
	pid: i32,
	prompt: string,
	neg := "dark empty background",
	foveated := true,
	snap := true,
) -> (x: f32, y: f32, box: Rect, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, {}, false
	} else {
		if window_id == 0 || len(strings.trim_space(prompt)) == 0 do return 0, 0, {}, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, {}, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"foveated":%s,"snap":%s,"prompt":`, window_id, foveated ? "true" : "false", snap ? "true" : "false")
		write_json_string(&sb, prompt)
		strings.write_string(&sb, `,"neg":`)
		write_json_string(&sb, len(neg) > 0 ? neg : "dark empty background")
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.ane_locate", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return 0, 0, {}, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return 0, 0, {}, false

		nx := jf32(res, "x", -1)
		ny := jf32(res, "y", -1)
		if nx < 0 || nx > 1 || ny < 0 || ny > 1 do return 0, 0, {}, false
		return nx, ny, reflex_parse_box(res), true
	}
}

reflex_sidecar_locate :: proc(
	window_id: u32,
	pid: i32,
	prompt: string,
	neg := "dark empty background",
	foveated := true,
) -> (x: f32, y: f32, ok: bool) {
	rx, ry, _, rok := reflex_sidecar_locate_box(window_id, pid, prompt, neg, foveated, true)
	return rx, ry, rok
}

// Locates text (supports `|` alternatives) via Apple Vision ANE OCR over the live 120 Hz SCStream.
reflex_sidecar_ocr_locate_box :: proc(
	window_id: u32,
	pid: i32,
	text: string,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	accurate := false,
) -> (x: f32, y: f32, box: Rect, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, {}, false
	} else {
		if window_id == 0 || len(strings.trim_space(text)) == 0 do return 0, 0, {}, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, {}, false

		alts := strings.split(text, "|", context.temp_allocator)
		for alt in alts {
			needle := strings.trim_space(alt)
			if len(needle) == 0 do continue

			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(
				&sb,
				`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":%s,"text":`,
				window_id, rx, ry, rw, rh, accurate ? "true" : "false",
			)
			write_json_string(&sb, needle)
			strings.write_byte(&sb, '}')

			resp, rok := reflex_sidecar_rpc_call("reflex.ocr_locate", strings.to_string(sb), context.temp_allocator)
			if !rok {
				reflex_wid_untrack(window_id)
				return 0, 0, {}, false
			}
			res, pok := reflex_parse_result_obj(resp)
			if !pok || !jbool(res, "ok", false) do continue

			nx := jf32(res, "x", -1)
			ny := jf32(res, "y", -1)
			if nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1 {
				return nx, ny, reflex_parse_box(res), true
			}
		}
		return 0, 0, {}, false
	}
}

reflex_sidecar_ocr_locate :: proc(
	window_id: u32,
	pid: i32,
	text: string,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	accurate := false,
) -> (x: f32, y: f32, ok: bool) {
	ox, oy, _, ook := reflex_sidecar_ocr_locate_box(window_id, pid, text, rx, ry, rw, rh, accurate)
	return ox, oy, ook
}

// Returns exact start (sx, sy) -> end (ex, ey) drag coordinates + tight bounding box for any
// substring/phrase on the live 120 Hz SCStream via `VNRecognizedText.boundingBoxForRange:` (~7-18 ms).
reflex_sidecar_ocr_span :: proc(
	window_id: u32,
	pid: i32,
	phrase: string,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	nth: int = 0,
) -> (start_x, start_y, end_x, end_y: f32, box: Rect, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, 0, 0, {}, false
	} else {
		if window_id == 0 || len(strings.trim_space(phrase)) == 0 do return 0, 0, 0, 0, {}, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, 0, 0, {}, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(
			&sb,
			`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"nth":%d,"phrase":`,
			window_id, rx, ry, rw, rh, max(0, nth),
		)
		write_json_string(&sb, phrase)
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.ocr_span", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return 0, 0, 0, 0, {}, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return 0, 0, 0, 0, {}, false

		sx := jf32(res, "start_x", -1)
		sy := jf32(res, "start_y", -1)
		ex := jf32(res, "end_x", -1)
		ey := jf32(res, "end_y", -1)
		if sx < 0 || ex < 0 || sy < 0 || ey < 0 do return 0, 0, 0, 0, {}, false
		b := Rect{
			x = jf32(res, "x", sx),
			y = jf32(res, "y", sy),
			w = jf32(res, "w", max(ex - sx, 0)),
			h = jf32(res, "h", 0.02),
		}
		return sx, sy, ex, ey, b, true
	}
}

// Waits for a real pixel transition in [rx, ry, rw, rh] via the daemon's 120 Hz Metal tile-diff
// kernel (~8 ms wakeup, 0 CGWindowList polling). Returns `(wait_ms, changed)`.
reflex_sidecar_wait_change :: proc(
	window_id: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	diff_thresh: f32 = 0.015,
	timeout_ms: int = 350,
) -> (wait_ms: f32, changed: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return -1, false
	} else {
		if window_id == 0 || timeout_ms <= 0 do return -1, false
		if !reflex_sidecar_session_open(window_id, pid) do return -1, false

		snap_p := fmt.tprintf(`{{"window_id":%d}}`, window_id)
		_, sok := reflex_sidecar_rpc_call("reflex.snapshot_baseline", snap_p, context.temp_allocator)
		if !sok {
			reflex_wid_untrack(window_id)
			return -1, false
		}
		params := fmt.tprintf(
			`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"diff_thresh":%.4f,"timeout_ms":%d}}`,
			window_id, rx, ry, rw, rh, diff_thresh, timeout_ms,
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.wait_change", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return -1, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok do return -1, false
		if !jbool(res, "ok", false) do return -1, false
		return jf32(res, "wait_ms", 0), true
	}
}

// Zero-token live visual watcher (`reflex.watch`): sleeps on 120 Hz SCStream frames at <1% CPU
// and wakes immediately on Metal diff, text appear/disappear, or ANE visual prompt match (or abort).
reflex_sidecar_watch :: proc(
	window_id: u32,
	pid: i32,
	mode: string,
	text := "",
	prompt := "",
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	diff_thresh: f32 = 0.015,
	timeout_ms: int = 5000,
) -> (triggered: bool, aborted: bool, supported: bool, hit_x: f32, hit_y: f32) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false, false, false, 0, 0
	} else {
		if window_id == 0 || timeout_ms <= 0 do return false, false, false, 0, 0
		if !reflex_sidecar_session_open(window_id, pid) do return false, false, false, 0, 0

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(
			&sb,
			`{{"window_id":%d,"mode":"%s","roi":[%.4f,%.4f,%.4f,%.4f],"diff_thresh":%.4f,"timeout_ms":%d`,
			window_id, mode, rx, ry, rw, rh, diff_thresh, timeout_ms,
		)
		if len(text) > 0 {
			strings.write_string(&sb, `,"text":`)
			write_json_string(&sb, text)
		}
		if len(prompt) > 0 {
			strings.write_string(&sb, `,"prompt":`)
			write_json_string(&sb, prompt)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.watch", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return false, false, false, 0, 0
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return false, false, false, 0, 0
		return jbool(res, "triggered", false), jbool(res, "aborted", false), true, jf32(res, "x", 0), jf32(res, "y", 0)
	}
}

@(private = "file")
reflex_parse_ocr_nodes_arr :: proc(res: json.Object, allocator := context.temp_allocator) -> ([]Ui_Node, bool) {
	nv, has_nodes := res["nodes"]
	if !has_nodes do return nil, false
	arr, is_arr := nv.(json.Array)
	if !is_arr do return nil, false

	out := make([dynamic]Ui_Node, 0, len(arr), allocator)
	for item in arr {
		obj, ook := item.(json.Object)
		if !ook do continue
		lbl := jstr(obj, "label")
		if len(lbl) == 0 do continue
		x := jf32(obj, "x", 0)
		y := jf32(obj, "y", 0)
		w := jf32(obj, "w", 0)
		h := jf32(obj, "h", 0)
		append(&out, Ui_Node{
			role   = .Button,
			label  = strings.clone(lbl, allocator),
			bounds = Rect{x = x, y = y, w = w, h = h},
			flags  = {.Enabled, .Ocr_Derived},
		})
	}
	return out[:], true
}

// Always-hot dirty-region delta OCR over changed Metal 16x16 tiles (~0.2 ms cache hit,
// ~10-28 ms localized delta). Falls back cleanly to `reflex.ocr_nodes` on v0.2.0 daemons.
reflex_sidecar_ocr_delta :: proc(
	window_id: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	accurate := false,
	max_nodes: int = 192,
	allocator := context.temp_allocator,
) -> ([]Ui_Node, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return nil, false
	} else {
		if window_id == 0 do return nil, false
		if !reflex_sidecar_session_open(window_id, pid) do return nil, false

		params := fmt.tprintf(
			`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":%s,"max_nodes":%d}}`,
			window_id, rx, ry, rw, rh, accurate ? "true" : "false", clamp(max_nodes, 1, 256),
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.ocr_delta", params, context.temp_allocator)
		if rok {
			if res, pok := reflex_parse_result_obj(resp); pok && jbool(res, "ok", false) {
				if nodes, nok := reflex_parse_ocr_nodes_arr(res, allocator); nok {
					return nodes, true
				}
			}
		}
		return reflex_sidecar_ocr_nodes(window_id, pid, rx, ry, rw, rh, accurate, max_nodes, allocator)
	}
}

// Captures OCR nodes directly from the daemon's live 120 Hz SCStream CVPixelBuffer
// (zero CGWindowList screenshot copy!).
reflex_sidecar_ocr_nodes :: proc(
	window_id: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	accurate := false,
	max_nodes: int = 192,
	allocator := context.temp_allocator,
) -> ([]Ui_Node, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return nil, false
	} else {
		if window_id == 0 do return nil, false
		if !reflex_sidecar_session_open(window_id, pid) do return nil, false

		params := fmt.tprintf(
			`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":%s,"max_nodes":%d}}`,
			window_id, rx, ry, rw, rh, accurate ? "true" : "false", clamp(max_nodes, 1, 256),
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.ocr_nodes", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return nil, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return nil, false
		return reflex_parse_ocr_nodes_arr(res, allocator)
	}
}

// ── Cross-Platform <1 µs Mid-Flight Steering / Abort Stamp Check ─────────────
// Written atomically by Diri daemon on Stop or live-steer so `session_act_batch`
// halts within 1 step (~1-8 ms) even when `diri-reflex` is not installed.

cua_abort_stamp_path :: proc(allocator := context.temp_allocator) -> string {
	home := cua_home_dir(context.temp_allocator)
	if len(home) == 0 do return ""
	tid := strings.trim_space(os.get_env("DIRI_THREAD_ID", context.temp_allocator))
	if len(tid) > 0 {
		return fmt.aprintf("%s/.diri-odin/cua-abort-%s", home, tid, allocator = allocator)
	}
	return fmt.aprintf("%s/.diri-odin/cua-abort", home, allocator = allocator)
}

cua_abort_stamp_read :: proc() -> i64 {
	path := cua_abort_stamp_path(context.temp_allocator)
	if len(path) == 0 || !os.exists(path) do return 0
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return 0
	s := strings.trim_space(string(data))
	v, ok := strconv.parse_i64(s)
	return ok ? v : 0
}

cua_abort_stamp_triggered :: proc(start_stamp: i64) -> bool {
	cur := cua_abort_stamp_read()
	return cur > 0 && cur > start_stamp
}
