package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PUBLIC OSS CLIENT SEAM FOR OPTIONAL `diri-reflex` SIDECAR (Apache-2.0)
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
g_reflex_mu: sync.Mutex

@(private = "file")
g_reflex_open_wids: [REFLEX_MAX_CLIENT_WIDS]u32

@(private = "file")
g_reflex_wait_init_done: bool = false

// Opening a session on a window macOS does not draw (minimised, on no display) takes the sidecar
// about 2 s to refuse. Waits only use it to finish sooner, so after a refusal they skip it for this
// long. Asking for a picture or a control still tries every time.
g_reflex_open_retry_after := 30 * time.Second

@(private = "file")
Reflex_Refusal :: struct {
	wid: u32,
	at:  time.Tick,
}

@(private = "file")
g_reflex_refused: [REFLEX_MAX_CLIENT_WIDS]Reflex_Refusal

@(private = "file")
reflex_recently_refused :: proc(wid: u32) -> bool {
	sync.mutex_lock(&g_reflex_mu)
	defer sync.mutex_unlock(&g_reflex_mu)
	for r in g_reflex_refused {
		if r.wid == wid do return time.tick_since(r.at) < g_reflex_open_retry_after
	}
	return false
}

@(private = "file")
reflex_note_open :: proc(wid: u32, ok: bool) {
	sync.mutex_lock(&g_reflex_mu)
	defer sync.mutex_unlock(&g_reflex_mu)
	slot := 0
	for r, i in g_reflex_refused {
		if r.wid == wid {
			slot = i
			break
		}
		if r.at._nsec < g_reflex_refused[slot].at._nsec do slot = i // the oldest one goes
	}
	if !ok {
		g_reflex_refused[slot] = {wid, time.tick_now()}
	} else if g_reflex_refused[slot].wid == wid {
		g_reflex_refused[slot] = {}
	}
}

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
	sync.mutex_lock(&g_reflex_mu)
	defer sync.mutex_unlock(&g_reflex_mu)
	for w in g_reflex_open_wids {
		if w == wid do return true
	}
	return false
}

@(private = "file")
reflex_wid_track :: proc(wid: u32) {
	if wid == 0 do return
	sync.mutex_lock(&g_reflex_mu)
	defer sync.mutex_unlock(&g_reflex_mu)
	for w in g_reflex_open_wids {
		if w == wid do return
	}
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
	sync.mutex_lock(&g_reflex_mu)
	defer sync.mutex_unlock(&g_reflex_mu)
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
			return "", false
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
		sync.mutex_lock(&g_reflex_mu)
		already_tried := g_reflex_wait_init_done
		g_reflex_wait_init_done = true
		sync.mutex_unlock(&g_reflex_mu)
		if already_tried do return false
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
// `to_wait`: only wanted to end a wait sooner, so a window it refused lately is not asked again.
reflex_sidecar_session_open :: proc(window_id: u32, pid: i32, to_wait := false) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if window_id == 0 do return false
		if reflex_wid_tracked(window_id) && reflex_sidecar_daemon_listening() {
			return true
		}
		if to_wait && reflex_recently_refused(window_id) do return false
		if !reflex_sidecar_ensure_daemon() do return false
		params := fmt.tprintf(`{{"window_id":%d,"pid":%d}}`, window_id, pid)
		resp, rok := reflex_sidecar_rpc_call("reflex.session_open", params, context.temp_allocator)
		opened := false
		if rok {
			if res, ok := reflex_parse_result_obj(resp); ok do opened = jbool(res, "ok", false)
		}
		reflex_note_open(window_id, opened)
		if !opened do return false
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
		snapshot_wids: [REFLEX_MAX_CLIENT_WIDS]u32
		sync.mutex_lock(&g_reflex_mu)
		snapshot_wids = g_reflex_open_wids
		g_reflex_open_wids = {}
		sync.mutex_unlock(&g_reflex_mu)
		for w in snapshot_wids {
			if w != 0 {
				params := fmt.tprintf(`{{"window_id":%d}}`, w)
				_, _ = reflex_sidecar_rpc_call("reflex.session_close", params, context.temp_allocator)
			}
		}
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
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
) -> (x: f32, y: f32, box: Rect, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, {}, false
	} else {
		if window_id == 0 || len(strings.trim_space(prompt)) == 0 do return 0, 0, {}, false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, {}, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"foveated":%s,"snap":%s`, window_id, foveated ? "true" : "false", snap ? "true" : "false")
		if rx > 0.001 || ry > 0.001 || rw < 0.999 || rh < 0.999 {
			fmt.sbprintf(&sb, `,"roi":[%.4f,%.4f,%.4f,%.4f]`, rx, ry, rw, rh)
		}
		strings.write_string(&sb, `,"prompt":`)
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

// ── Moonshot IPC Seams (Strictly over JSON-RPC 2.0 Unix Socket) ──────────────

Reflex_Batch_Hit :: struct {
	prompt:     string,
	x:          f32,
	y:          f32,
	confidence: f32,
	margin:     f32,
}

// Waits for an ROI animation/transition to settle visually using the sidecar's
// <0.2 ms 16x16 Metal tile-diff detector (`reflex.wait_stable`). Replaces fixed
// animation sleeps on macOS popovers, sheets, and mirrored iOS push/pop transitions.
// Returns `(wait_ms, settled, supported)`. `supported == false` lets callers fall back cleanly.
reflex_sidecar_wait_stable :: proc(
	window_id: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	quiet_ms: int = 70,
	motion_thresh: f32 = 0.004,
	wait_motion_first := false,
	timeout_ms: int = 2000,
) -> (wait_ms: f32, settled: bool, supported: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return -1, false, false
	} else {
		if window_id == 0 || timeout_ms <= 0 do return -1, false, false
		if !reflex_sidecar_session_open(window_id, pid, to_wait = true) do return -1, false, false

		qms := clamp(quiet_ms, 15, 2000)
		to := clamp(timeout_ms, 50, 30_000)
		params := fmt.tprintf(
			`{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"quiet_ms":%d,"motion_thresh":%.5f,"wait_motion_first":%s,"timeout_ms":%d}}`,
			window_id, rx, ry, rw, rh, qms, motion_thresh, wait_motion_first ? "true" : "false", to,
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.wait_stable", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return -1, false, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok do return -1, false, false
		if !jbool(res, "ok", false) do return -1, false, false
		return jf32(res, "wait_ms", 0), jbool(res, "settled", false), true
	}
}

// Locates up to 64 visual prompts simultaneously in ONE ANE forward pass (`reflex.ane_locate_batch`).
reflex_sidecar_ane_locate_batch :: proc(
	window_id: u32,
	pid: i32,
	prompts: []string,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	allocator := context.temp_allocator,
) -> ([]Reflex_Batch_Hit, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return nil, false
	} else {
		if window_id == 0 || len(prompts) == 0 do return nil, false
		if !reflex_sidecar_session_open(window_id, pid) do return nil, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"prompts":[`, window_id, rx, ry, rw, rh)
		n := min(len(prompts), 64)
		for i in 0 ..< n {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, prompts[i])
		}
		strings.write_string(&sb, `]}`)

		resp, rok := reflex_sidecar_rpc_call("reflex.ane_locate_batch", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return nil, false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return nil, false
		rv, has_r := res["results"]
		if !has_r do return nil, false
		arr, is_arr := rv.(json.Array)
		if !is_arr do return nil, false

		out := make([dynamic]Reflex_Batch_Hit, 0, len(arr), allocator)
		for item in arr {
			obj, ook := item.(json.Object)
			if !ook || !jbool(obj, "ok", false) do continue
			append(&out, Reflex_Batch_Hit{
				prompt     = strings.clone(jstr(obj, "prompt"), allocator),
				x          = jf32(obj, "x", 0),
				y          = jf32(obj, "y", 0),
				confidence = jf32(obj, "confidence", 0),
				margin     = jf32(obj, "margin", 0),
			})
		}
		return out[:], true
	}
}

// Queries the live semantic spatial screen graph (`reflex.graph_query`) for a target
// positioned by `relation` (right_of, left_of, below, above, inside, same_row, nearest_to)
// relative to `anchor`. Returns normalized center `(x, y)` and matched label.
reflex_sidecar_graph_query :: proc(
	window_id: u32,
	pid: i32,
	anchor: string,
	relation: string,
	target_kind := "any",
	target_text := "",
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	allocator := context.temp_allocator,
) -> (x: f32, y: f32, label: string, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, 0, "", false
	} else {
		if window_id == 0 || len(strings.trim_space(anchor)) == 0 do return 0, 0, "", false
		if !reflex_sidecar_session_open(window_id, pid) do return 0, 0, "", false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"include_controls":true,"limit":4,"anchor":`, window_id, rx, ry, rw, rh)
		write_json_string(&sb, anchor)
		strings.write_string(&sb, `,"relation":`)
		write_json_string(&sb, len(relation) > 0 ? relation : "right_of")
		strings.write_string(&sb, `,"target_kind":`)
		write_json_string(&sb, len(target_kind) > 0 ? target_kind : "any")
		if len(target_text) > 0 {
			strings.write_string(&sb, `,"target_text":`)
			write_json_string(&sb, target_text)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.graph_query", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return 0, 0, "", false
		}
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return 0, 0, "", false
		mv, has_m := res["matches"]
		if !has_m do return 0, 0, "", false
		arr, is_arr := mv.(json.Array)
		if !is_arr || len(arr) == 0 do return 0, 0, "", false
		first, fok := arr[0].(json.Object)
		if !fok do return 0, 0, "", false

		cx := jf32(first, "cx", -1)
		cy := jf32(first, "cy", -1)
		if cx < 0 || cx > 1 || cy < 0 || cy > 1 do return 0, 0, "", false
		return cx, cy, strings.clone(jstr(first, "label"), allocator), true
	}
}

// Runs a compiled zero-LLM visual-motor policy state machine inside `diri-reflex`
// (`reflex.policy_run`) and returns the raw JSON result object (including any
// structured `escalate_ood` payload for System-2 patching).
reflex_sidecar_policy_run :: proc(
	window_id: u32,
	pid: i32,
	policy_json: string,
	items_json := "",
	allocator := context.allocator,
) -> (result_json: string, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", false
	} else {
		if len(strings.trim_space(policy_json)) == 0 do return "", false
		if !reflex_sidecar_ensure_daemon() do return "", false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"policy":%s`, window_id, pid, policy_json)
		if len(strings.trim_space(items_json)) > 0 {
			fmt.sbprintf(&sb, `,"items":%s`, items_json)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.policy_run", strings.to_string(sb), allocator)
		if !rok do return "", false
		return resp, true
	}
}

// Local on-device micro-brain classification (`reflex.decide`, $0 cloud tokens).
reflex_sidecar_decide :: proc(
	question: string,
	context_text: string,
	choices: []string,
	include_screen := false,
	window_id: u32 = 0,
	pid: i32 = 0,
	allocator := context.temp_allocator,
) -> (choice: string, confidence: f32, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", 0, false
	} else {
		if len(choices) < 2 do return "", 0, false
		if !reflex_sidecar_daemon_listening() do return "", 0, false
		if include_screen && window_id != 0 {
			_ = reflex_sidecar_session_open(window_id, pid)
		}

		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"question":`)
		write_json_string(&sb, question)
		strings.write_string(&sb, `,"context":`)
		write_json_string(&sb, context_text)
		fmt.sbprintf(&sb, `,"include_screen":%s,"choices":[`, include_screen ? "true" : "false")
		n := min(len(choices), 16)
		for i in 0 ..< n {
			if i > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, choices[i])
		}
		strings.write_string(&sb, `]}`)

		resp, rok := reflex_sidecar_rpc_call("reflex.decide", strings.to_string(sb), context.temp_allocator)
		if !rok do return "", 0, false
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return "", 0, false
		return strings.clone(jstr(res, "choice"), allocator), jf32(res, "confidence", 0), true
	}
}

// Local on-device micro-copy / structured extraction (`reflex.micro_gen`, $0 cloud tokens).
reflex_sidecar_micro_gen :: proc(
	task: string,
	context_text: string,
	template_str := "",
	include_screen := false,
	window_id: u32 = 0,
	pid: i32 = 0,
	allocator := context.temp_allocator,
) -> (output: string, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", false
	} else {
		if !reflex_sidecar_daemon_listening() do return "", false
		if include_screen && window_id != 0 {
			_ = reflex_sidecar_session_open(window_id, pid)
		}

		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"task":`)
		write_json_string(&sb, task)
		strings.write_string(&sb, `,"context":`)
		write_json_string(&sb, context_text)
		if len(template_str) > 0 {
			strings.write_string(&sb, `,"template":`)
			write_json_string(&sb, template_str)
		}
		fmt.sbprintf(&sb, `,"include_screen":%s}}`, include_screen ? "true" : "false")

		resp, rok := reflex_sidecar_rpc_call("reflex.micro_gen", strings.to_string(sb), context.temp_allocator)
		if !rok do return "", false
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return "", false
		return strings.clone(jstr(res, "output"), allocator), true
	}
}

// Records a named visual checkpoint in the per-window action journal (`reflex.checkpoint`).
reflex_sidecar_checkpoint :: proc(window_id: u32, pid: i32, name: string) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if window_id == 0 do return false
		if !reflex_sidecar_session_open(window_id, pid) do return false
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"name":`, window_id, pid)
		write_json_string(&sb, len(name) > 0 ? name : "checkpoint")
		strings.write_byte(&sb, '}')
		resp, rok := reflex_sidecar_rpc_call("reflex.checkpoint", strings.to_string(sb), context.temp_allocator)
		if !rok do return false
		res, pok := reflex_parse_result_obj(resp)
		return pok && jbool(res, "ok", false)
	}
}

// Rewinds the last `steps` actions (or back to `to_checkpoint`) strictly on `window_id`
// without stealing focus or touching any other window (`reflex.rewind`).
reflex_sidecar_rewind :: proc(
	window_id: u32,
	steps: int = 1,
	to_checkpoint := "",
	verify_visual := true,
) -> (rewound: int, visual_verified: bool, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, false, false
	} else {
		if window_id == 0 do return 0, false, false
		if !reflex_sidecar_daemon_listening() do return 0, false, false
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"steps":%d,"verify_visual":%s`, window_id, max(1, steps), verify_visual ? "true" : "false")
		if len(to_checkpoint) > 0 {
			strings.write_string(&sb, `,"to_checkpoint":`)
			write_json_string(&sb, to_checkpoint)
		}
		strings.write_byte(&sb, '}')
		resp, rok := reflex_sidecar_rpc_call("reflex.rewind", strings.to_string(sb), context.temp_allocator)
		if !rok do return 0, false, false
		res, pok := reflex_parse_result_obj(resp)
		if !pok || !jbool(res, "ok", false) do return 0, false, false
		return jint(res, "steps_rewound", 0), jbool(res, "visual_verified", false), true
	}
}

// ── State Signatures & Self-Verifying Action Seams (JSON-RPC 2.0 IPC Only) ──

Reflex_Verified_Act_Result :: struct {
	ok:         bool,
	executed:   bool,
	verified:   bool,
	retried:    bool,
	rewound:    bool,
	is_stuck:   bool,
	is_ood:     bool,
	state:      string,
	similarity: f32,
	error_msg:  string,
}

// Pure JSON-RPC response parser for `reflex.state_learn`.
reflex_parse_state_learn_resp :: proc(resp: string) -> (learned: bool, count: int, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return false, 0, false
	return jbool(res, "learned", true), jint(res, "samples", jint(res, "count", 1)), true
}

// Pure JSON-RPC response parser for `reflex.state_classify`.
// Respects explicit `is_stuck`/`is_ood` booleans from the sidecar; when omitted, derives
// `is_stuck` from `prev_similarity`/`checkpoint_similarity > 0.98` and `is_ood` from
// `"ood"`/`"unknown"` state labels.
reflex_parse_state_classify_resp :: proc(
	resp: string,
	expected_state := "",
	allocator := context.temp_allocator,
) -> (state: string, similarity: f32, is_stuck: bool, is_ood: bool, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return "", 0, false, false, false

	st := jstr(res, "state", jstr(res, "state_name"))
	sim := jf32(res, "similarity", jf32(res, "score", jf32(res, "cosine", 0)))

	_, has_is_stuck := res["is_stuck"]
	_, has_stuck := res["stuck"]
	stuck := jbool(res, "is_stuck", jbool(res, "stuck", false))
	if !has_is_stuck && !has_stuck {
		pre_sim := jf32(res, "prev_similarity", jf32(res, "checkpoint_similarity", 0))
		if pre_sim > 0.98 do stuck = true
	}

	_, has_is_ood := res["is_ood"]
	_, has_ood := res["ood"]
	ood := jbool(res, "is_ood", jbool(res, "ood", false))
	if !has_is_ood && !has_ood {
		if strings.equal_fold(st, "ood") || strings.equal_fold(st, "unknown") {
			ood = true
		} else if len(expected_state) > 0 && len(st) > 0 && !strings.equal_fold(st, expected_state) && sim < 0.75 {
			ood = true
		}
	}

	return strings.clone(st, allocator), sim, stuck, ood, true
}

// Pure JSON-RPC response parser for `reflex.state_diff`.
reflex_parse_state_diff_resp :: proc(resp: string) -> (similarity: f32, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return 0, false
	return jf32(res, "cosine_similarity", jf32(res, "similarity", jf32(res, "cosine", jf32(res, "score", 0)))), true
}

// Pure JSON-RPC response parser for `reflex.verified_act`.
reflex_parse_verified_act_resp :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> (res_out: Reflex_Verified_Act_Result, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok do return {}, false
	_, has_ok := res["ok"]
	if !has_ok do return {}, false

	st := jstr(res, "post_state", jstr(res, "state", jstr(res, "observed_state")))
	err_s := jstr(res, "error")
	out := Reflex_Verified_Act_Result{
		ok         = jbool(res, "ok", false),
		executed   = jbool(res, "executed", jbool(res, "ok", false)),
		verified   = jbool(res, "verified", jbool(res, "state_verified", false)),
		retried    = jbool(res, "retried", false),
		rewound    = jbool(res, "rewound", false),
		is_stuck   = jbool(res, "is_stuck", jbool(res, "stuck", false)),
		is_ood     = jbool(res, "is_ood", jbool(res, "ood", false)),
		state      = strings.clone(st, allocator),
		similarity = jf32(res, "cosine_similarity", jf32(res, "similarity", jf32(res, "score", 0))),
		error_msg  = strings.clone(err_s, allocator),
	}
	return out, true
}

// Teaches `diri-reflex` a named per-app visual state signature + optional transition edge
// (`prev_state` --`action_label`--> `state_name`) strictly over `~/.diri-odin/reflex.sock`.
reflex_sidecar_state_learn :: proc(
	wid: u32,
	pid: i32,
	app_id: string,
	state_name: string,
	prev_state := "",
	action_label := "",
) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if wid == 0 || len(strings.trim_space(state_name)) == 0 do return false
		if !reflex_sidecar_daemon_listening() do return false
		if !reflex_sidecar_session_open(wid, pid) do return false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"app_id":`, wid, pid)
		write_json_string(&sb, app_id)
		strings.write_string(&sb, `,"state_name":`)
		write_json_string(&sb, state_name)
		if len(prev_state) > 0 {
			strings.write_string(&sb, `,"prev_state":`)
			write_json_string(&sb, prev_state)
		}
		if len(action_label) > 0 {
			strings.write_string(&sb, `,"action_label":`)
			write_json_string(&sb, action_label)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.state_learn", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return false
		}
		learned, _, pok := reflex_parse_state_learn_resp(resp)
		return pok && learned
	}
}

// Classifies the current live frame of `wid` against learned per-app visual state signatures
// (`reflex.state_classify`), reporting stuck (`cos > 0.98`) and OOD anomalies.
reflex_sidecar_state_classify :: proc(
	wid: u32,
	pid: i32,
	app_id: string,
	expected_state := "",
	allocator := context.temp_allocator,
) -> (state: string, similarity: f32, is_stuck: bool, is_ood: bool, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", 0, false, false, false
	} else {
		if wid == 0 do return "", 0, false, false, false
		if !reflex_sidecar_daemon_listening() do return "", 0, false, false, false
		if !reflex_sidecar_session_open(wid, pid) do return "", 0, false, false, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"app_id":`, wid, pid)
		write_json_string(&sb, app_id)
		if len(expected_state) > 0 {
			strings.write_string(&sb, `,"expected_state":`)
			write_json_string(&sb, expected_state)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.state_classify", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return "", 0, false, false, false
		}
		return reflex_parse_state_classify_resp(resp, expected_state, allocator)
	}
}

// Saves a named 768-D semantic state checkpoint in `diri-reflex` for subsequent `state_diff`.
reflex_sidecar_state_diff_save_checkpoint :: proc(
	wid: u32,
	pid: i32,
	app_id: string,
	checkpoint_name := "checkpoint",
) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if wid == 0 do return false
		if !reflex_sidecar_daemon_listening() do return false
		if !reflex_sidecar_session_open(wid, pid) do return false

		cp := len(checkpoint_name) > 0 ? checkpoint_name : "checkpoint"
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"app_id":`, wid, pid)
		write_json_string(&sb, app_id)
		strings.write_string(&sb, `,"save_checkpoint":`)
		write_json_string(&sb, cp)
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.state_diff", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return false
		}
		_, pok := reflex_parse_state_diff_resp(resp)
		return pok
	}
}

// Computes cosine similarity between the current live frame of `wid` and a named checkpoint
// (`reflex.state_diff`, scoped by `app_id` to match `reflex_sidecar_state_diff_save_checkpoint`).
// Values > 0.98 indicate no meaningful visual transition (stuck).
reflex_sidecar_state_diff :: proc(
	wid: u32,
	pid: i32,
	app_id: string,
	checkpoint_name := "checkpoint",
) -> (similarity: f32, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return 0, false
	} else {
		if wid == 0 do return 0, false
		if !reflex_sidecar_daemon_listening() do return 0, false
		if !reflex_sidecar_session_open(wid, pid) do return 0, false

		cp := len(checkpoint_name) > 0 ? checkpoint_name : "checkpoint"
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"app_id":`, wid, pid)
		write_json_string(&sb, app_id)
		strings.write_string(&sb, `,"checkpoint":`)
		write_json_string(&sb, cp)
		strings.write_string(&sb, `,"checkpoint_name":`)
		write_json_string(&sb, cp)
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.state_diff", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return 0, false
		}
		return reflex_parse_state_diff_resp(resp)
	}
}

// Executes a single sidecar-verified action with optional expected post-state and auto-rewind
// (`reflex.verified_act`). Returns graceful `( {}, false )` when `diri-reflex` isn't listening.
reflex_sidecar_verified_act :: proc(
	wid: u32,
	pid: i32,
	app_id: string,
	action_json: string,
	verify_state := "",
	auto_rewind := false,
	checkpoint_name := "",
	allocator := context.temp_allocator,
) -> (res_out: Reflex_Verified_Act_Result, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}, false
	} else {
		if wid == 0 || len(strings.trim_space(action_json)) == 0 do return {}, false
		if !reflex_sidecar_daemon_listening() do return {}, false
		if !reflex_sidecar_session_open(wid, pid) do return {}, false

		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"window_id":%d,"pid":%d,"app_id":`, wid, pid)
		write_json_string(&sb, app_id)
		fmt.sbprintf(&sb, `,"action":%s,"auto_retry":true,"auto_rewind":%s`, strings.trim_space(action_json), auto_rewind ? "true" : "false")
		if len(verify_state) > 0 {
			strings.write_string(&sb, `,"expected_state":`)
			write_json_string(&sb, verify_state)
			strings.write_string(&sb, `,"verify_state":`)
			write_json_string(&sb, verify_state)
		}
		if len(checkpoint_name) > 0 {
			strings.write_string(&sb, `,"checkpoint":`)
			write_json_string(&sb, checkpoint_name)
		}
		strings.write_byte(&sb, '}')

		resp, rok := reflex_sidecar_rpc_call("reflex.verified_act", strings.to_string(sb), context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return {}, false
		}
		return reflex_parse_verified_act_resp(resp, allocator)
	}
}

// Parses fused OCR text + Metal Sobel UI control nodes returned by `reflex.graph_dump`.
reflex_parse_graph_dump_nodes :: proc(
	resp: string,
	max_nodes: int = MAX_NODES,
	allocator := context.temp_allocator,
) -> ([]Ui_Node, bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return nil, false
	nv, has_n := res["nodes"]
	if !has_n do return nil, false
	arr, is_arr := nv.(json.Array)
	if !is_arr do return nil, false

	cap_n := clamp(max_nodes > 0 ? max_nodes : MAX_NODES, 1, MAX_NODES)
	out := make([dynamic]Ui_Node, 0, min(len(arr), cap_n), allocator)
	for item in arr {
		if len(out) >= cap_n do break
		o, ook := item.(json.Object)
		if !ook do continue
		x := jf32(o, "x", 0)
		y := jf32(o, "y", 0)
		w := jf32(o, "w", 0)
		h := jf32(o, "h", 0)
		if w <= 0.0005 || h <= 0.0005 do continue
		kind := strings.to_lower(strings.trim_space(jstr(o, "kind", "text")), context.temp_allocator)
		sub := strings.to_lower(strings.trim_space(jstr(o, "subtype")), context.temp_allocator)
		lbl := strings.trim_space(jstr(o, "label"))
		role := Node_Role.Static_Text
		flags := Node_Flags{.Ocr_Derived, .Enabled}
		if kind == "control" {
			flags += {.Focusable}
			switch sub {
			case "input":     role = .Text_Field; flags += {.Editable}
			case "row":       role = .Row
			case "container": role = .Dialog
			case:             role = .Button
			}
			if len(lbl) == 0 {
				lbl = len(sub) > 0 ? sub : "control"
			}
		} else if len(lbl) == 0 {
			continue
		}
		append(&out, Ui_Node{
			role   = role,
			flags  = flags,
			bounds = Rect{x = x, y = y, w = w, h = h},
			label  = strings.clone(lbl, allocator),
		})
	}
	return out[:], true
}

// Fetches fused Apple Vision OCR + Metal Sobel UI controls (`reflex.graph_dump`) in one ~25 ms
// RPC pass for automatic Sparse-AX desktop fusion into the Unified Scene Graph.
reflex_sidecar_graph_dump :: proc(
	window_id: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
	include_controls := true,
	max_nodes: int = MAX_NODES,
	allocator := context.temp_allocator,
) -> ([]Ui_Node, bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return nil, false
	} else {
		if window_id == 0 do return nil, false
		if !reflex_sidecar_daemon_listening() do return nil, false
		if !reflex_sidecar_session_open(window_id, pid) do return nil, false

		params := fmt.tprintf(
			`{{"window_id":%d,"pid":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"accurate":false,"include_controls":%s}}`,
			window_id, pid, rx, ry, rw, rh, include_controls ? "true" : "false",
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.graph_dump", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return nil, false
		}
		return reflex_parse_graph_dump_nodes(resp, max_nodes, allocator)
	}
}

// ── Spatial Canvas Inspection IPC Seam (`reflex.canvas_inspect`) ─────────────
// Pairs cleanly with the companion `diri-reflex` Metal canvas occupancy / zoom analyzer
// so canvas agents (Excalidraw, tldraw, Figma, Miro) know zoom_pct & open drawing regions.

Reflex_Canvas_Inspect_Result :: struct {
	free_rect:      Rect, // Normalized [0..1] largest open drawing region on canvas
	zoom_pct:       f32,  // Estimated canvas zoom percentage (e.g. 100.0, 5.0; 0 if unknown)
	occupied_count: int,  // Count of detected occupied strokes / shapes / clusters
	is_zoom_normal: bool, // True when zoom_pct is in normal interactive range (50..400%)
	occupied_ratio: f32,  // Normalized occupied canvas area ratio (0..1)
	clipped:        bool,
	collision:      bool,
	elapsed_ms:     f32,
	ok:             bool,
}

reflex_parse_canvas_inspect_resp :: proc(resp: string) -> Reflex_Canvas_Inspect_Result {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return {}

	zoom := jf32(res, "zoom_pct", jf32(res, "zoom", 0))
	_, has_zn := res["is_zoom_normal"]
	zn := has_zn ? jbool(res, "is_zoom_normal", true) : (zoom == 0 || (zoom >= 50.0 && zoom <= 400.0))

	out := Reflex_Canvas_Inspect_Result{
		zoom_pct       = zoom,
		occupied_count = jint(res, "occupied_count", 0),
		is_zoom_normal = zn,
		occupied_ratio = clamp(jf32(res, "occupied_ratio", 0), f32(0.0), f32(1.0)),
		clipped        = jbool(res, "clipped", false),
		collision      = jbool(res, "collision", false),
		elapsed_ms     = jf32(res, "elapsed_ms", 0),
		ok             = true,
	}
	if fv, has_f := res["free_rect"]; has_f {
		#partial switch fr in fv {
		case json.Array:
			if len(fr) == 4 {
				f_at :: proc(v: json.Value) -> f32 {
					#partial switch n in v {
					case json.Float:   return f32(n)
					case json.Integer: return f32(n)
					}
					return 0
				}
				out.free_rect = Rect{x = f_at(fr[0]), y = f_at(fr[1]), w = f_at(fr[2]), h = f_at(fr[3])}
			}
		case json.Object:
			out.free_rect = Rect{
				x = jf32(fr, "x", 0),
				y = jf32(fr, "y", 0),
				w = jf32(fr, "w", 0),
				h = jf32(fr, "h", 0),
			}
		}
	}
	return out
}

// Queries `diri-reflex` (`reflex.canvas_inspect`) for largest free canvas rect, zoom percentage,
// and occupied cluster count on `wid`. Returns graceful `{ok = false}` when Reflex isn't listening.
reflex_sidecar_canvas_inspect :: proc(
	wid: u32,
	pid: i32,
	rx: f32 = 0,
	ry: f32 = 0,
	rw: f32 = 1,
	rh: f32 = 1,
) -> Reflex_Canvas_Inspect_Result {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}
	} else {
		if wid == 0 do return {}
		if !reflex_sidecar_daemon_listening() do return {}
		if !reflex_sidecar_session_open(wid, pid) do return {}

		params := fmt.tprintf(
			`{{"window_id":%d,"pid":%d,"roi":[%.4f,%.4f,%.4f,%.4f]}}`,
			wid, pid, rx, ry, rw, rh,
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.canvas_inspect", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(wid)
			return {}
		}
		return reflex_parse_canvas_inspect_resp(resp)
	}
}

// ── Reactive ROI Watch IPC Seam (`reflex.watch_roi`) ─────────────────────────
// Zero-idle-token Metal GPU ROI hash + localized ROI-cropped Vision OCR for `cua_watch`
// on mirrored iPhone (`mirror:`) and sparse-AX/Electron desktop windows (`win:`).

Reflex_Watch_Roi_Result :: struct {
	changed:    bool,
	hash:       u64,
	elapsed_ms: f32,
	nodes:      []Ui_Node,
	has_nodes:  bool,
	ok:         bool,
}

reflex_parse_watch_roi_resp :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> Reflex_Watch_Roi_Result {
	res, pok := reflex_parse_result_obj(resp)
	if !pok || !jbool(res, "ok", false) do return {}

	out := Reflex_Watch_Roi_Result{
		changed    = jbool(res, "changed", false),
		elapsed_ms = jf32(res, "elapsed_ms", 0),
		ok         = true,
	}
	if hv, has_h := res["hash"]; has_h {
		#partial switch h in hv {
		case json.Integer: out.hash = u64(h)
		case json.Float:   out.hash = u64(h)
		case json.String:
			if parsed, ok_p := strconv.parse_u64(strings.trim_space(h)); ok_p {
				out.hash = parsed
			}
		}
	}
	if nodes, nok := reflex_parse_ocr_nodes_arr(res, allocator); nok {
		out.nodes = nodes
		out.has_nodes = true
	}
	return out
}

reflex_sidecar_watch_roi :: proc(
	window_id: u32,
	pid: i32,
	rx, ry, rw, rh: f32,
	prev_hash: u64 = 0,
	ocr_on_change := true,
	allocator := context.temp_allocator,
) -> Reflex_Watch_Roi_Result {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}
	} else {
		if window_id == 0 do return {}
		if !reflex_sidecar_daemon_listening() do return {}
		if !reflex_sidecar_session_open(window_id, pid) do return {}

		params := fmt.tprintf(
			`{{"window_id":%d,"pid":%d,"roi":[%.4f,%.4f,%.4f,%.4f],"prev_hash":%d,"ocr_on_change":%s}}`,
			window_id, pid, rx, ry, rw, rh, prev_hash, ocr_on_change ? "true" : "false",
		)
		resp, rok := reflex_sidecar_rpc_call("reflex.watch_roi", params, context.temp_allocator)
		if !rok {
			reflex_wid_untrack(window_id)
			return {}
		}
		return reflex_parse_watch_roi_resp(resp, allocator)
	}
}

// ── Live VideoToolbox H.264 Stream IPC Seam (`reflex.stream_*`) ──────────────
// Strictly preserves the Apache-2.0 `~/.diri-odin/reflex.sock` OS-process IPC boundary.
// Compiles cleanly to a no-op on Linux, Windows, and Intel Macs; returns graceful
// `( {}, false )` when `diri-reflex` is not listening or lacks stream methods.

Reflex_Stream_Start_Result :: struct {
	ok:           bool,
	stream_id:    string,
	window_id:    u32,
	url:          string,
	ws_url:       string,
	token:        string,
	codec:        string,
	bind:         string,
	port:         int,
	width:        int,
	height:       int,
	max_fps:      int,
	bitrate_kbps: int,
	interactive:  bool,
	encode_ms:    f32,
	first_idr_ms: f32,
	error_msg:    string,
}

Reflex_Stream_Stop_Result :: struct {
	ok:        bool,
	stopped:   int,
	stream_id: string,
	window_id: u32,
	error_msg: string,
}

Reflex_Stream_Status_Entry :: struct {
	stream_id:   string,
	window_id:   u32,
	url:         string,
	ws_url:      string,
	token:       string,
	codec:       string,
	port:        int,
	width:       int,
	height:      int,
	clients:     int,
	frames_sent: u64,
	bytes_sent:  u64,
	fps:         f32,
	encode_ms:   f32,
	interactive: bool,
	active:      bool,
}

Reflex_Stream_Status_Result :: struct {
	ok:        bool,
	streams:   []Reflex_Stream_Status_Entry,
	error_msg: string,
}

@(private = "file")
reflex_json_u64 :: proc(obj: json.Object, key: string, def: u64 = 0) -> u64 {
	v, ok := obj[key]
	if !ok do return def
	#partial switch n in v {
	case json.Integer: return n >= 0 ? u64(n) : def
	case json.Float:   return n >= 0 ? u64(n) : def
	case json.String:
		if parsed, pok := strconv.parse_u64(strings.trim_space(n)); pok do return parsed
	}
	return def
}

// Pure JSON-RPC params serializer for `reflex.stream_start`.
reflex_build_stream_start_params :: proc(
	wid: u32,
	max_fps: int = 30,
	max_width: int = 1280,
	bitrate_kbps: int = 2500,
	bind: string = "local",
	port: int = 0,
	interactive: bool = true,
	allocator := context.temp_allocator,
) -> string {
	eff_fps := clamp(max_fps > 0 ? max_fps : 30, 1, 60)
	eff_w := clamp(max_width > 0 ? max_width : 1280, 320, 3840)
	eff_br := clamp(bitrate_kbps > 0 ? bitrate_kbps : 2500, 250, 20000)
	eff_bind := strings.trim_space(bind)
	if len(eff_bind) == 0 do eff_bind = "local"
	eff_port := clamp(port, 0, 65535)

	sb := strings.builder_make(allocator)
	fmt.sbprintf(
		&sb,
		`{{"window_id":%d,"max_fps":%d,"max_width":%d,"bitrate_kbps":%d,"bind":`,
		wid, eff_fps, eff_w, eff_br,
	)
	write_json_string(&sb, eff_bind)
	fmt.sbprintf(&sb, `,"port":%d,"interactive":%s}}`, eff_port, interactive ? "true" : "false")
	return strings.to_string(sb)
}

// Pure JSON-RPC params serializer for `reflex.stream_stop`.
reflex_build_stream_stop_params :: proc(
	stream_id: string = "",
	wid: u32 = 0,
	allocator := context.temp_allocator,
) -> string {
	sid := strings.trim_space(stream_id)
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	wrote := false
	if len(sid) > 0 && sid != "all" {
		strings.write_string(&sb, `"stream_id":`)
		write_json_string(&sb, sid)
		wrote = true
	}
	if wid != 0 {
		if wrote do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"window_id":%d`, wid)
		wrote = true
	}
	if sid == "all" || (!wrote) {
		if wrote do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"all":true`)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Pure JSON-RPC params serializer for `reflex.stream_status`.
reflex_build_stream_status_params :: proc(
	stream_id: string = "",
	allocator := context.temp_allocator,
) -> string {
	sid := strings.trim_space(stream_id)
	if len(sid) == 0 do return strings.clone("{}", allocator)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"stream_id":`)
	write_json_string(&sb, sid)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Pure JSON-RPC response parser for `reflex.stream_start`.
reflex_parse_stream_start_resp :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> (out: Reflex_Stream_Start_Result, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok do return {}, false

	out.ok = jbool(res, "ok", false)
	if !out.ok {
		out.error_msg = strings.clone(jstr(res, "error", "reflex stream_start failed"), allocator)
		return out, false
	}

	out.stream_id = strings.clone(jstr(res, "stream_id"), allocator)
	out.window_id = u32(max(0, jint(res, "window_id", jint(res, "wid", 0))))
	out.url = strings.clone(jstr(res, "url"), allocator)
	out.ws_url = strings.clone(jstr(res, "ws_url"), allocator)
	out.token = strings.clone(jstr(res, "token"), allocator)
	out.codec = strings.clone(jstr(res, "codec", "h264"), allocator)
	out.bind = strings.clone(jstr(res, "bind", "local"), allocator)
	out.port = max(0, jint(res, "port", 0))
	out.width = max(0, jint(res, "width", 0))
	out.height = max(0, jint(res, "height", 0))
	out.max_fps = max(0, jint(res, "max_fps", 0))
	out.bitrate_kbps = max(0, jint(res, "bitrate_kbps", 0))
	out.interactive = jbool(res, "interactive", true)
	out.encode_ms = jf32(res, "encode_ms", jf32(res, "avg_encode_ms", 0))
	out.first_idr_ms = jf32(res, "first_idr_ms", jf32(res, "idr_ms", 0))
	return out, true
}

// Pure JSON-RPC response parser for `reflex.stream_stop`.
reflex_parse_stream_stop_resp :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> (out: Reflex_Stream_Stop_Result, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok do return {}, false

	out.ok = jbool(res, "ok", false)
	out.stopped = max(0, jint(res, "stopped", out.ok ? 1 : 0))
	out.stream_id = strings.clone(jstr(res, "stream_id"), allocator)
	out.window_id = u32(max(0, jint(res, "window_id", jint(res, "wid", 0))))
	if !out.ok {
		out.error_msg = strings.clone(jstr(res, "error", "reflex stream_stop failed"), allocator)
		return out, false
	}
	return out, true
}

@(private = "file")
reflex_parse_stream_status_entry :: proc(
	o: json.Object,
	allocator := context.temp_allocator,
) -> Reflex_Stream_Status_Entry {
	return Reflex_Stream_Status_Entry{
		stream_id   = strings.clone(jstr(o, "stream_id"), allocator),
		window_id   = u32(max(0, jint(o, "window_id", jint(o, "wid", 0)))),
		url         = strings.clone(jstr(o, "url"), allocator),
		ws_url      = strings.clone(jstr(o, "ws_url"), allocator),
		token       = strings.clone(jstr(o, "token"), allocator),
		codec       = strings.clone(jstr(o, "codec", "h264"), allocator),
		port        = max(0, jint(o, "port", 0)),
		width       = max(0, jint(o, "width", 0)),
		height      = max(0, jint(o, "height", 0)),
		clients     = max(0, jint(o, "clients", 0)),
		frames_sent = reflex_json_u64(o, "frames_sent", 0),
		bytes_sent  = reflex_json_u64(o, "bytes_sent", 0),
		fps         = jf32(o, "fps", 0),
		encode_ms   = jf32(o, "encode_ms", jf32(o, "avg_encode_ms", 0)),
		interactive = jbool(o, "interactive", true),
		active      = jbool(o, "active", true),
	}
}

// Pure JSON-RPC response parser for `reflex.stream_status`.
// Accepts either `{"result":{"ok":true,"streams":[...]}}` or a single-stream result object.
reflex_parse_stream_status_resp :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> (out: Reflex_Stream_Status_Result, ok: bool) {
	res, pok := reflex_parse_result_obj(resp)
	if !pok do return {}, false

	out.ok = jbool(res, "ok", false)
	if !out.ok {
		out.error_msg = strings.clone(jstr(res, "error", "reflex stream_status failed"), allocator)
		return out, false
	}

	if sv, has_s := res["streams"]; has_s {
		if arr, is_arr := sv.(json.Array); is_arr {
			entries := make([dynamic]Reflex_Stream_Status_Entry, 0, len(arr), allocator)
			for item in arr {
				o, is_o := item.(json.Object)
				if !is_o do continue
				append(&entries, reflex_parse_stream_status_entry(o, allocator))
			}
			out.streams = entries[:]
			return out, true
		}
	}

	if len(jstr(res, "stream_id")) > 0 || jint(res, "window_id", 0) > 0 {
		entries := make([]Reflex_Stream_Status_Entry, 1, allocator)
		entries[0] = reflex_parse_stream_status_entry(res, allocator)
		out.streams = entries
	}
	return out, true
}

// Starts a hardware VideoToolbox H.264 WebSocket stream on `wid` via `diri-reflex`.
// No-op on Linux, Windows, and Intel Macs.
reflex_sidecar_stream_start :: proc(
	wid: u32,
	max_fps: int = 30,
	max_width: int = 1280,
	bitrate_kbps: int = 2500,
	bind: string = "local",
	port: int = 0,
	interactive: bool = true,
	allocator := context.temp_allocator,
) -> (res_out: Reflex_Stream_Start_Result, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}, false
	} else {
		if wid == 0 do return {}, false
		if !reflex_sidecar_ensure_daemon() do return {}, false
		params := reflex_build_stream_start_params(wid, max_fps, max_width, bitrate_kbps, bind, port, interactive, context.temp_allocator)
		resp, rok := reflex_sidecar_rpc_call("reflex.stream_start", params, context.temp_allocator)
		if !rok do return {}, false
		return reflex_parse_stream_start_resp(resp, allocator)
	}
}

// Stops one or all active VideoToolbox H.264 streams in `diri-reflex`.
// No-op on Linux, Windows, and Intel Macs.
reflex_sidecar_stream_stop :: proc(
	stream_id: string = "",
	wid: u32 = 0,
	allocator := context.temp_allocator,
) -> (res_out: Reflex_Stream_Stop_Result, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}, false
	} else {
		if !reflex_sidecar_daemon_listening() do return {}, false
		params := reflex_build_stream_stop_params(stream_id, wid, context.temp_allocator)
		resp, rok := reflex_sidecar_rpc_call("reflex.stream_stop", params, context.temp_allocator)
		if !rok do return {}, false
		return reflex_parse_stream_stop_resp(resp, allocator)
	}
}

// Queries status for one or all active VideoToolbox H.264 streams in `diri-reflex`.
// No-op on Linux, Windows, and Intel Macs.
reflex_sidecar_stream_status :: proc(
	stream_id: string = "",
	allocator := context.temp_allocator,
) -> (res_out: Reflex_Stream_Status_Result, ok: bool) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return {}, false
	} else {
		if !reflex_sidecar_daemon_listening() do return {}, false
		params := reflex_build_stream_status_params(stream_id, context.temp_allocator)
		resp, rok := reflex_sidecar_rpc_call("reflex.stream_status", params, context.temp_allocator)
		if !rok do return {}, false
		return reflex_parse_stream_status_resp(resp, allocator)
	}
}
