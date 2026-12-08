package cua

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED SURFACE REGISTRY & PLATFORM HAL FFI BINDINGS
//
// Routes any surface ID transparently to its fastest native backend:
//   - `tab:<id>`    -> Pure Odin CDP (Chrome background tab, 0 focus steal)
//   - `win:<wid>`   -> macOS AXUIElement + ScreenCaptureKit + Vision OCR
//   - `mirror:<wid>`-> macOS iPhone Mirroring (ScreenCaptureKit + Vision OCR)
//   - `sim:<udid>`  -> Headless iOS Simulator (CoreSimulator / simctl + Vision)
//   - `mock:<id>`   -> Deterministic in-memory surface (tests + 10-agent bench)
// ═════════════════════════════════════════════════════════════════════════════

when ODIN_OS == .Darwin {
	foreign import cua_shims "../build/cua_shims.a"
} else {
	foreign import cua_shims "../build/cua_shims.a"
}

Cua_Permissions :: struct {
	accessibility:    bool,
	screen_recording: bool,
}

Cua_Window_Info :: struct {
	window_id:        u32,
	pid:              i32,
	x, y, w, h:       f32,
	is_onscreen:      bool,
	is_iphone_mirror: bool,
	app_name:         [128]u8,
	title:            [256]u8,
	bundle_id:        [128]u8,
}

Cua_Raw_Node :: struct {
	native_id:  u64,
	parent_idx: u16,
	role:       u8,
	flags:      u8,
	x, y, w, h: f32,
	label:      [160]u8,
	value:      [160]u8,
}

Cua_Sim_Info :: struct {
	udid:    [64]u8,
	name:    [128]u8,
	runtime: [64]u8,
	booted:  bool,
}

Cua_Cursor_Overlay_Event :: struct {
	agent_slot:  u32,
	kind:        u8,
	window_id:   u32, // target CGWindowID; 0 = use win_* below
	win_x:       f32,
	win_y:       f32,
	win_w:       f32,
	win_h:       f32,
	norm_x:      f32,
	norm_y:      f32,
	target_x:    f32,
	target_y:    f32,
	target_w:    f32,
	target_h:    f32,
	rgba:        u32,
	agent_label: [32]u8, // "" = no label
}

Cua_Open_Result :: struct {
	ok:       bool,
	pid:      i32,
	app_name: [128]u8,
	error:    [160]u8,
}

Cua_Llama_Result :: struct {
	ok:         bool,
	available:  bool,
	confidence: f32,
	latency_ms: f32,
	output:     [128]u8,
	error:      [160]u8,
}

@(default_calling_convention = "c")
foreign cua_shims {
	cua_hal_check_permissions  :: proc() -> Cua_Permissions ---
	cua_hal_process_rss_bytes  :: proc() -> u64 ---
	cua_hal_list_windows       :: proc(out: ^Cua_Window_Info, cap: i32) -> i32 ---
	cua_hal_read_ax_tree       :: proc(pid: i32, window_id: u32, out: ^Cua_Raw_Node, cap: i32, max_depth: i32, timeout_ms: i32) -> i32 ---
	cua_hal_ax_press           :: proc(pid: i32, native_id: u64) -> bool ---
	cua_hal_ax_set_value       :: proc(pid: i32, native_id: u64, value: cstring) -> bool ---
	cua_hal_capture_window_ocr :: proc(window_id: u32, max_w: i32, max_h: i32, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_hal_post_mouse         :: proc(pid: i32, window_id: u32, norm_x, norm_y: f32, is_right, is_double: bool) -> bool ---
	cua_hal_post_scroll        :: proc(pid: i32, window_id: u32, norm_x, norm_y, dx, dy: f32) -> bool ---
	cua_hal_post_key           :: proc(pid: i32, keycode: u16, mods: u32) -> bool ---
	cua_hal_post_text          :: proc(pid: i32, utf8_text: cstring) -> bool ---
	cua_hal_post_swipe         :: proc(pid: i32, window_id: u32, x0, y0, x1, y1: f32, duration_ms: u16) -> bool ---
	cua_hal_cursor_overlay     :: proc(ev: ^Cua_Cursor_Overlay_Event) ---
	cua_hal_gui_session_available :: proc() -> bool ---
	cua_hal_default_browser_path  :: proc(out: [^]u8, cap: i32) -> i32 ---
	cua_hal_overlay_run_main_loop  :: proc() ---
	cua_hal_overlay_quit_main_loop :: proc() ---
	cua_hal_overlay_loop_running   :: proc() -> bool ---
	cua_hal_overlay_window_count   :: proc() -> i32 ---
	cua_hal_overlay_describe_lane  :: proc(slot: u32, out: [^]u8, cap: i32) -> i32 ---
	cua_hal_overlay_render_png     :: proc(path: cstring, dark: bool, lanes: i32, rgba: [^]u32, labels: [^]cstring) -> bool ---
	cua_hal_frontmost_pid          :: proc() -> i32 ---
	cua_hal_activate_pid           :: proc(pid: i32) -> bool ---
	cua_hal_open                   :: proc(target: cstring, app: cstring, activate: bool) -> Cua_Open_Result ---
	cua_hal_app_is_active          :: proc(pid: i32) -> bool ---
	cua_hal_app_name               :: proc(pid: i32, out: [^]u8, cap: i32) -> i32 ---

	cua_sim_list               :: proc(out: ^Cua_Sim_Info, cap: i32) -> i32 ---
	cua_sim_any_booted         :: proc() -> bool ---
	cua_sim_boot_headless      :: proc(udid: cstring) -> bool ---
	cua_sim_observe_ocr        :: proc(udid: cstring, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_sim_tap                :: proc(udid: cstring, norm_x, norm_y: f32) -> bool ---
	cua_sim_swipe              :: proc(udid: cstring, x0, y0, x1, y1: f32, duration_ms: u16) -> bool ---
	cua_sim_type_text          :: proc(udid: cstring, utf8_text: cstring) -> bool ---
	cua_sim_open_url           :: proc(udid: cstring, url: cstring) -> bool ---

	cua_llama_is_available     :: proc() -> bool ---
	cua_llama_load_model       :: proc(gguf_path: cstring, n_ctx: i32, n_gpu_layers: i32) -> bool ---
	cua_llama_unload_model     :: proc() ---
	cua_llama_is_loaded        :: proc() -> bool ---
	cua_llama_infer_constrained :: proc(prompt: cstring, gbnf_grammar: cstring, max_tokens: i32) -> Cua_Llama_Result ---
}

cstr_buf_to_string :: proc(buf: []u8) -> string {
	for i := 0; i < len(buf); i += 1 {
		if buf[i] == 0 do return string(buf[:i])
	}
	return string(buf)
}

@(private = "file")
raw_nodes_to_ui :: proc(raw: []Cua_Raw_Node, allocator := context.temp_allocator) -> []Ui_Node {
	out := make([]Ui_Node, len(raw), allocator)
	for i := 0; i < len(raw); i += 1 {
		r := raw[i]
		out[i] = Ui_Node{
			parent    = r.parent_idx,
			role      = Node_Role(min(int(r.role), int(Node_Role.Scroll_Area))),
			flags     = transmute(Node_Flags)r.flags,
			bounds    = Rect{r.x, r.y, r.w, r.h},
			label     = strings.clone(cstr_buf_to_string(r.label[:]), allocator),
			value     = strings.clone(cstr_buf_to_string(r.value[:]), allocator),
			native_id = r.native_id,
		}
	}
	return out
}

// ── Deterministic In-Memory Mock Surface (for Tests & 10-Agent Benchmarks) ───

Mock_Surface_State :: struct {
	info:       Surface_Info,
	nodes:      [dynamic]Ui_Node,
	scroll_y:   f32,
	action_cnt: int,
}

Surface_Registry :: struct {
	cdp_port:  int,
	mocks:     [dynamic]Mock_Surface_State,
	mock_only: bool, // True in unit tests / isolated benchmarks
}

registry_init :: proc(reg: ^Surface_Registry, mock_only := false) {
	reg^ = {}
	reg.cdp_port = cdp_resolve_port()
	reg.mock_only = mock_only
	reg.mocks = make([dynamic]Mock_Surface_State, 0, 16)
}

registry_destroy :: proc(reg: ^Surface_Registry) {
	if reg == nil do return
	for &m in reg.mocks {
		delete(m.info.id)
		delete(m.info.title)
		delete(m.info.app_or_url)
		for n in m.nodes {
			delete(n.label)
			delete(n.value)
		}
		delete(m.nodes)
	}
	delete(reg.mocks)
	reg^ = {}
}

registry_add_mock :: proc(
	reg: ^Surface_Registry,
	id: string,
	kind: Surface_Kind,
	title: string,
	app_or_url: string,
	nodes: []Ui_Node,
) {
	m := Mock_Surface_State{
		info = Surface_Info{
			id         = strings.clone(id),
			kind       = kind,
			title      = strings.clone(title),
			app_or_url = strings.clone(app_or_url),
			viewport_w = 1280,
			viewport_h = 800,
		},
		nodes = make([dynamic]Ui_Node, 0, len(nodes)),
	}
	for n in nodes {
		c := n
		c.label = strings.clone(n.label)
		c.value = strings.clone(n.value)
		append(&m.nodes, c)
	}
	append(&reg.mocks, m)
}

registry_find_mock :: proc(reg: ^Surface_Registry, id: string) -> ^Mock_Surface_State {
	for &m in reg.mocks {
		if m.info.id == id do return &m
	}
	return nil
}

// Lists ALL unified surfaces (Chrome tabs + macOS apps + iPhone Mirroring + iOS Simulators + mocks).
registry_list_surfaces :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	filter := "",
	allocator := context.temp_allocator,
	only_prefix := "",
) -> [dynamic]Surface_Info {
	out := make([dynamic]Surface_Info, 0, 32, allocator)
	f_low := strings.to_lower(strings.trim_space(filter), context.temp_allocator)

	matches_filter :: proc(info: Surface_Info, f_low: string) -> bool {
		if len(f_low) == 0 do return true
		if strings.contains(strings.to_lower(info.id, context.temp_allocator), f_low) do return true
		if strings.contains(strings.to_lower(info.title, context.temp_allocator), f_low) do return true
		if strings.contains(strings.to_lower(info.app_or_url, context.temp_allocator), f_low) do return true
		if strings.contains(surface_kind_str(info.kind), f_low) do return true
		return false
	}

	// 1. Registered mock surfaces (tests / benchmarks)
	for m in reg.mocks {
		info := m.info
		info.leased_by = sm != nil ? session_owner_of(sm, info.id) : ""
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}
	if reg.mock_only do return out
	want :: proc(only, prefix: string) -> bool {
		return len(only) == 0 || only == prefix
	}

	// 2. Agent browser tabs (only when it is already running; listing never launches it),
	//    or the browser named by DIRI_CUA_CDP_PORT.
	tab_port := 0
	if want(only_prefix, "tab") {
		tab_port = ab_find_running()
		if tab_port == 0 && len(os.get_env("DIRI_CUA_CDP_PORT", context.temp_allocator)) == 0 {
			tab_port = reg.cdp_port
		}
	}
	tabs := tab_port > 0 ? cdp_list_tabs(tab_port, context.temp_allocator) : nil
	for t in tabs {
		info := t
		info.leased_by = sm != nil ? session_owner_of(sm, info.id) : ""
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.ws_url = strings.clone(info.ws_url, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	// 3. macOS desktop windows + iPhone Mirroring
	wins: [64]Cua_Window_Info
	wn: i32 = 0
	if want(only_prefix, "win") || want(only_prefix, "mirror") {
		wn = cua_hal_list_windows(&wins[0], i32(len(wins)))
	}
	for i := 0; i < int(wn); i += 1 {
		w := wins[i]
		kind := w.is_iphone_mirror ? Surface_Kind.Iphone_Mirror : Surface_Kind.Desktop_Window
		prefix := w.is_iphone_mirror ? "mirror" : "win"
		sid := fmt.tprintf("%s:%d", prefix, w.window_id)
		info := Surface_Info{
			id         = sid,
			kind       = kind,
			title      = cstr_buf_to_string(w.title[:]),
			app_or_url = cstr_buf_to_string(w.app_name[:]),
			pid        = w.pid,
			window_id  = w.window_id,
			viewport_w = w.w,
			viewport_h = w.h,
			leased_by  = sm != nil ? session_owner_of(sm, sid) : "",
		}
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	// 4. iOS Simulators (booted first)
	sims: [16]Cua_Sim_Info
	sn: i32 = 0
	if want(only_prefix, "sim") && cua_sim_any_booted() {
		sn = cua_sim_list(&sims[0], i32(len(sims)))
	}
	for i := 0; i < int(sn); i += 1 {
		s := sims[i]
		if !s.booted do continue
		udid := cstr_buf_to_string(s.udid[:])
		sid := fmt.tprintf("sim:%s", udid)
		info := Surface_Info{
			id         = sid,
			kind       = .Ios_Simulator,
			title      = cstr_buf_to_string(s.name[:]),
			app_or_url = cstr_buf_to_string(s.runtime[:]),
			udid       = udid,
			viewport_w = 393,
			viewport_h = 852,
			leased_by  = sm != nil ? session_owner_of(sm, sid) : "",
		}
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.udid = strings.clone(info.udid, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	return out
}

registry_resolve_surface :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	allocator := context.temp_allocator,
) -> (Surface_Info, bool) {
	// Only ask the backend that owns the id's prefix: listing everything runs
	// `simctl` and window enumeration on every observe and every action.
	all := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = surface_id_prefix(surface_id))
	for info in all {
		if info.id == surface_id {
			res := info
			res.id = strings.clone(info.id, allocator)
			res.title = strings.clone(info.title, allocator)
			res.app_or_url = strings.clone(info.app_or_url, allocator)
			res.ws_url = strings.clone(info.ws_url, allocator)
			res.udid = strings.clone(info.udid, allocator)
			res.leased_by = strings.clone(info.leased_by, allocator)
			return res, true
		}
	}
	return {}, false
}

// Observes any surface, commits into the session's ping-pong arena, and formats
// either a full compact `@ref` tree or an incremental structural diff.
registry_observe_with_stats :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	mode: Observe_Mode,
	max_nodes: int,
	allocator := context.allocator,
) -> (text: string, stats: Ui_Diff_Stats, err_msg: string) {
	sess, lerr := session_acquire(sm, surface_id, agent_id)
	if lerr != "" do return "", {}, lerr

	info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator)
	if !found do return "", {}, fmt.tprintf("surface not found: %s", surface_id)

	raw_nodes: []Ui_Node
	switch info.kind {
	case .Mock_Surface:
		if m := registry_find_mock(reg, surface_id); m != nil {
			raw_nodes = m.nodes[:]
		}

	case .Browser_Tab:
		cdp_nodes, ok := cdp_observe_tab(info.ws_url, context.temp_allocator)
		if !ok do return "", {}, "failed to observe Chrome tab via CDP"
		raw_nodes = cdp_nodes[:]

	case .Desktop_Window:
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cnt: i32 = 0
		if mode != .Vision {
			// Web content sits 15-30 levels deep in browser windows.
			cnt = cua_hal_read_ax_tree(info.pid, info.window_id, &raw_buf[0], MAX_NODES, 48, 300)
		}
		// Automatic Vision OCR fallback for canvas/video/iOS-on-Mac apps (like TikTok) that expose few AX nodes!
		if cnt < 3 {
			ocr_cnt := cua_hal_capture_window_ocr(info.window_id, 1280, 900, &raw_buf[0], MAX_NODES)
			if ocr_cnt > cnt do cnt = ocr_cnt
		}
		raw_nodes = raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)

	case .Iphone_Mirror:
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cnt := cua_hal_capture_window_ocr(info.window_id, 900, 1400, &raw_buf[0], MAX_NODES)
		raw_nodes = raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)

	case .Ios_Simulator:
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		cnt := cua_sim_observe_ocr(cudid, &raw_buf[0], MAX_NODES)
		raw_nodes = raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)

	case .Remote_Proxy:
		return "", {}, "remote surface proxy requires an active host connection"
	}

	prev, curr := session_commit_snapshot(sess, info.kind, info.title, info.app_or_url, raw_nodes, max_nodes)
	if mode == .Diff && prev != nil {
		text, stats = format_snapshot_diff(prev, curr, allocator)
		return text, stats, ""
	}
	stats.added = len(curr.nodes)
	return format_snapshot_tree(curr, allocator), stats, ""
}

registry_observe :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	mode: Observe_Mode,
	max_nodes: int,
	allocator := context.allocator,
) -> (text: string, err_msg: string) {
	t, _, e := registry_observe_with_stats(reg, sm, surface_id, agent_id, mode, max_nodes, allocator)
	return t, e
}

@(private = "file")
key_name_to_macos_keycode :: proc(key: string) -> u16 {
	switch strings.to_lower(key, context.temp_allocator) {
	case "enter", "return": return 36
	case "tab":             return 48
	case "space", " ":      return 49
	case "backspace":       return 51
	case "escape", "esc":   return 53
	case "left":            return 123
	case "right":           return 124
	case "down":            return 125
	case "up":              return 126
	case "a":               return 0
	case "c":               return 8
	case "v":               return 9
	case "w":               return 13
	case "r":               return 15
	case "t":               return 17
	}
	return 36
}

// Moves this lane's on-screen agent cursor to the action point (desktop windows and iPhone
// Mirroring; browser tabs draw their own in-page cursor). No-op without the AppKit loop.
@(private = "file")
emit_macos_overlay :: proc(sm: ^Session_Manager, info: Surface_Info, ev: Motion_Event) {
	if !sm.overlay_on do return
	if info.kind != .Desktop_Window && info.kind != .Iphone_Mirror do return
	oe := cursor_overlay_event(info, ev)
	cua_hal_cursor_overlay(&oe)
}

cursor_overlay_event :: proc(info: Surface_Info, ev: Motion_Event) -> Cua_Cursor_Overlay_Event {
	oe: Cua_Cursor_Overlay_Event
	oe.agent_slot = ev.agent_slot
	oe.kind = u8(ev.kind)
	oe.window_id = info.window_id
	oe.win_w = info.viewport_w
	oe.win_h = info.viewport_h
	oe.norm_x = clamp(ev.to_x, 0, 1)
	oe.norm_y = clamp(ev.to_y, 0, 1)
	oe.target_x = ev.target.x
	oe.target_y = ev.target.y
	oe.target_w = ev.target.w
	oe.target_h = ev.target.h
	oe.rgba = ev.rgba
	// Label only names the agent when the model gave it a name; the default id says nothing.
	if ev.agent_name != DEFAULT_AGENT_ID {
		n := min(len(ev.agent_name), len(oe.agent_label) - 1)
		if n > 0 do copy(oe.agent_label[:n], ev.agent_name[:n])
	}
	return oe
}

// Executes one Action on the resolved surface and records cursor telemetry.
registry_exec_action :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	sess: ^Agent_Session,
	snap: ^Ui_Snapshot,
	act: Action,
) -> (ok: bool, err_msg: string) {
	info, found := registry_resolve_surface(reg, sm, sess.surface_id, context.temp_allocator)
	if !found do return false, fmt.tprintf("surface not found: %s", sess.surface_id)

	// Resolve target node and normalized coordinates for telemetry + dispatch
	target_node: ^Ui_Node = nil
	tx: f32 = sess.last_x
	ty: f32 = sess.last_y
	trect: Rect
	mkind := Motion_Kind.Move
	mlabel := ""

	switch a in act {
	case Act_Click:
		mkind = .Click
		if a.ref > 0 {
			if n, nok := snapshot_find_ref(snap, a.ref); nok {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
				mlabel = n.label
			} else {
				return false, fmt.tprintf("unknown ref @%d", a.ref)
			}
		} else {
			tx, ty = a.x, a.y
		}
	case Act_Fill:
		mkind = .Fill
		if a.ref > 0 {
			if n, nok := snapshot_find_ref(snap, a.ref); nok {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
				mlabel = n.label
			} else {
				return false, fmt.tprintf("unknown ref @%d", a.ref)
			}
		}
	case Act_Scroll:
		mkind = .Scroll
		if a.ref > 0 {
			if n, nok := snapshot_find_ref(snap, a.ref); nok {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
			}
		}
	case Act_Swipe:
		mkind = .Swipe
		tx, ty = a.x1, a.y1
	case Act_Key:
		mkind = .Move
	case Act_Wait_Idle:
		// A wait must actually wait: models batch "fill, Enter, wait 2000" and
		// then read the page; returning at once read it before it loaded.
		time.sleep(time.Duration(min(int(a.timeout_ms), 10_000)) * time.Millisecond)
		return true, ""
	case Act_Goto:
		if info.kind != .Browser_Tab do return false, "goto works in browser tabs; open one with cua_open"
	}

	ev := session_record_motion(sm, sess, mkind, tx, ty, trect, mlabel)
	emit_macos_overlay(sm, info, ev)

	switch info.kind {
	case .Mock_Surface:
		return mock_exec_action(reg, sess.surface_id, act, target_node)

	case .Browser_Tab:
		return cdp_exec_action(info.ws_url, &ev, act, target_node)

	case .Desktop_Window, .Iphone_Mirror:
		before := focus_frontmost()
		ok_d, err_d, posted := desktop_exec_action(info, act, target_node, tx, ty)
		// AX actions return synchronously; posted events are handled a beat later, so watch briefly.
		fr := focus_guard_after(before, info.pid, action_name(act), posted ? 120 : 0, context.temp_allocator)
		if len(fr.note) > 0 do session_note_focus(sess, fr.note)
		trace_focus(fr.taken, fr.restored) // trace.odin
		return ok_d, err_d

	case .Ios_Simulator:
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		switch a in act {
		case Act_Click:
			return cua_sim_tap(cudid, tx, ty), ""
		case Act_Fill:
			_ = cua_sim_tap(cudid, tx, ty)
			return cua_sim_type_text(cudid, strings.clone_to_cstring(a.text, context.temp_allocator)), ""
		case Act_Swipe:
			return cua_sim_swipe(cudid, a.x0, a.y0, a.x1, a.y1, a.duration_ms), ""
		case Act_Scroll:
			y0: f32 = a.dy > 0 ? 0.72 : 0.28
			y1: f32 = a.dy > 0 ? 0.28 : 0.72
			return cua_sim_swipe(cudid, 0.5, y0, 0.5, y1, 180), ""
		case Act_Key:
			return cua_sim_type_text(cudid, strings.clone_to_cstring(a.key == "Enter" ? "\n" : a.key, context.temp_allocator)), ""
		case Act_Wait_Idle, Act_Goto:
			return true, ""
		}

	case .Remote_Proxy:
		return false, "remote surface proxy not connected"
	}
	return false, "unsupported surface action"
}

// Runs one action on a desktop window / iPhone Mirroring without activating its app: AX press
// and set-value first, else events posted to the app's pid (never the HID or session tap).
// `posted` reports whether synthetic events were used.
@(private = "file")
desktop_exec_action :: proc(info: Surface_Info, act: Action, target_node: ^Ui_Node, tx, ty: f32) -> (ok: bool, err: string, posted: bool) {
	switch a in act {
	case Act_Click:
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 && !a.right && !a.double {
			if cua_hal_ax_press(info.pid, target_node.native_id) {
				return true, "", false
			}
		}
		return cua_hal_post_mouse(info.pid, info.window_id, tx, ty, a.right, a.double), "", true
	case Act_Fill:
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
			if cua_hal_ax_set_value(info.pid, target_node.native_id, strings.clone_to_cstring(a.text, context.temp_allocator)) {
				if a.submit {
					_ = cua_hal_post_key(info.pid, 36, 0)
					return true, "", true
				}
				return true, "", false
			}
		}
		_ = cua_hal_post_mouse(info.pid, info.window_id, tx, ty, false, false)
		ok_t := cua_hal_post_text(info.pid, strings.clone_to_cstring(a.text, context.temp_allocator))
		if a.submit do _ = cua_hal_post_key(info.pid, 36, 0)
		return ok_t, "", true
	case Act_Key:
		return cua_hal_post_key(info.pid, key_name_to_macos_keycode(a.key), u32(a.mods)), "", true
	case Act_Scroll:
		return cua_hal_post_scroll(info.pid, info.window_id, tx, ty, a.dx, a.dy), "", true
	case Act_Swipe:
		return cua_hal_post_swipe(info.pid, info.window_id, a.x0, a.y0, a.x1, a.y1, a.duration_ms), "", true
	case Act_Wait_Idle, Act_Goto:
		return true, "", false
	}
	return false, "unsupported action", false
}

action_name :: proc(act: Action) -> string {
	switch _ in act {
	case Act_Click:     return "click"
	case Act_Fill:      return "fill"
	case Act_Key:       return "key"
	case Act_Scroll:    return "scroll"
	case Act_Swipe:     return "swipe"
	case Act_Wait_Idle: return "wait"
	case Act_Goto:      return "goto"
	}
	return "action"
}

@(private = "file")
mock_exec_action :: proc(reg: ^Surface_Registry, surface_id: string, act: Action, node: ^Ui_Node) -> (bool, string) {
	m := registry_find_mock(reg, surface_id)
	if m == nil do return false, "mock surface missing"
	m.action_cnt += 1

	switch a in act {
	case Act_Fill:
		if node == nil do return false, "fill requires valid ref"
		for &mn in m.nodes {
			if mn.native_id == node.native_id {
				delete(mn.value)
				mn.value = strings.clone(a.text)
				mn.flags += {.Focused}
				return true, ""
			}
		}
		return false, "target node not found in mock"
	case Act_Click:
		if node != nil {
			for &mn in m.nodes {
				if mn.native_id == node.native_id {
					if mn.role == .Checkbox {
						if .Checked in mn.flags {
							mn.flags -= {.Checked}
						} else {
							mn.flags += {.Checked}
						}
					} else if mn.role == .Button {
						delete(mn.value)
						mn.value = strings.clone("clicked")
					}
					return true, ""
				}
			}
		}
		return true, ""
	case Act_Scroll:
		m.scroll_y += a.dy
		return true, ""
	case Act_Swipe:
		m.scroll_y += (a.y0 - a.y1) * 800.0
		return true, ""
	case Act_Key, Act_Wait_Idle, Act_Goto:
		return true, ""
	}
	return true, ""
}

// "tab:ABC" -> "tab"; ids without a prefix match every backend.
surface_id_prefix :: proc(surface_id: string) -> string {
	if c := strings.index_byte(surface_id, ':'); c > 0 do return surface_id[:c]
	return ""
}
