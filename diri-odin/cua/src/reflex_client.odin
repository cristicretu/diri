package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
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

@(private = "file")
g_reflex_session_wid: u32 = 0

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

// Ensures the warm daemon is listening for passive Metal wait_change acceleration,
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
// Call `reflex_sidecar_session_close()` when the batch finishes to release ScreenCaptureKit.
reflex_sidecar_session_open :: proc(window_id: u32, pid: i32) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if window_id == 0 do return false
		if g_reflex_session_wid == window_id && reflex_sidecar_daemon_listening() {
			return true
		}
		if !reflex_sidecar_ensure_daemon() do return false
		params := fmt.tprintf(`{{"window_id":%d,"pid":%d}}`, window_id, pid)
		resp, rok := reflex_sidecar_rpc_call("reflex.session_open", params, context.temp_allocator)
		if !rok do return false
		res, ok := reflex_parse_result_obj(resp)
		if !ok || !jbool(res, "ok", false) do return false
		g_reflex_session_wid = window_id
		return true
	}
}

// Closes any active batch SCStream session inside the daemon (keeping ANE weights warm).
// Instant no-op when no Reflex session was opened during the batch.
reflex_sidecar_session_close :: proc() {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return
	} else {
		if g_reflex_session_wid == 0 do return
		g_reflex_session_wid = 0
		_, _ = reflex_sidecar_rpc_call("reflex.session_close", "{}", context.temp_allocator)
	}
}

// Asks the optional `diri-reflex` sidecar to visually locate `prompt` inside `window_id`
// over a reused warm session (~6 ms ANE on repeated calls inside a batch).
// Returns normalized (x, y, true) on hit, or (0, 0, false) when unavailable or not found.
reflex_sidecar_locate :: proc(
	window_id: u32,
	pid: i32,
	prompt: string,
	neg := "dark empty background",
	foveated := true,
) -> (x: f32, y: f32, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, false
	} else {
		if window_id == 0 || len(strings.trim_space(prompt)) == 0 do return 0, 0, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"foveated":%s,"prompt":`, foveated ? "true" : "false")
		write_json_string(&sb, prompt)
		strings.write_string(&sb, `,"neg":`)
		write_json_string(&sb, len(neg) > 0 ? neg : "dark empty background")
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.ane_locate", strings.to_string(sb), context.temp_allocator)
		if !rok {
			g_reflex_session_wid = 0
			return 0, 0, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return 0, 0, false

		nx := jf32(res, "x", -1)
		ny := jf32(res, "y", -1)
		if nx < 0 || nx > 1 || ny < 0 || ny > 1 do return 0, 0, false
		return nx, ny, true
	}
}

// Locates text (supports `|` alternatives) via Apple Vision ANE OCR over the live 120 Hz SCStream.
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
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, false
	} else {
		if window_id == 0 || len(strings.trim_space(text)) == 0 do return 0, 0, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, false

		alts := strings.split(text, "|", context.temp_allocator)
		for alt in alts {
			needle := strings.trim_space(alt)
			if len(needle) == 0 do continue

			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(
				&sb,
				`{{"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":%s,"text":`,
				rx, ry, rw, rh, accurate ? "true" : "false",
			)
			write_json_string(&sb, needle)
			strings.write_byte(&sb, '}')

			resp, rok := reflex_sidecar_rpc_call("reflex.ocr_locate", strings.to_string(sb), context.temp_allocator)
			if !rok {
				g_reflex_session_wid = 0
				return 0, 0, false
			}
			res, pok := reflex_parse_result_obj(resp)
			if !pok || !jbool(res, "ok", false) do continue

			nx := jf32(res, "x", -1)
			ny := jf32(res, "y", -1)
			if nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1 {
				return nx, ny, true
			}
		}
		return 0, 0, false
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

		_, sok := reflex_sidecar_rpc_call("reflex.snapshot_baseline", "{}", context.temp_allocator)
		if !sok {
			g_reflex_session_wid = 0
			return -1, false
		}
		params := fmt.tprintf(
			`{{"roi":[%.4f,%.4f,%.4f,%.4f],"diff_thresh":%.4f,"timeout_ms":%d}}`,
			rx, ry, rw, rh, diff_thresh, timeout_ms,
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.wait_change", params, context.temp_allocator)
		if !rok {
			g_reflex_session_wid = 0
			return -1, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok do return -1, false
		if !jbool(res, "ok", false) do return -1, false
		return jf32(res, "wait_ms", 0), true
	}
}

// Captures OCR nodes directly from the daemon's live 120 Hz SCStream CVPixelBuffer
// (zero CGWindowList screenshot copy!). Returns `(nodes, true)` when supported by
// `diri-reflex >= 0.2.0`, or `(nil, false)` to fall back cleanly to local capture.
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
			`{{"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":%s,"max_nodes":%d}}`,
			rx, ry, rw, rh, accurate ? "true" : "false", clamp(max_nodes, 1, 256),
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.ocr_nodes", params, context.temp_allocator)
		if !rok {
			g_reflex_session_wid = 0
			return nil, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return nil, false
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
}
