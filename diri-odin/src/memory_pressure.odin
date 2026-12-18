package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// MACOS MEMORY PRESSURE: AN ICON IN THE SIDEBAR'S FOOTER
//
// On macOS, listens to DISPATCH_SOURCE_TYPE_MEMORYPRESSURE (Warning / Critical).
// While memory pressure is Normal, each frame performs a single atomic load and
// returns immediately — zero syscalls, zero allocations, zero background work.
//
// When Warning or Critical pressure fires, samples per-session agent process tree
// RSS off the main thread (proc_pidinfo / proc_pid_rusage). If Diri's local agent
// processes use significant memory (>= 512 MiB total), shows one icon left of the
// sidebar's gear. Nothing opens by itself: a click on the icon lists the top sessions
// with Move (to a configured remote host via machine_move.odin) and Stop, and Hide
// takes the icon away until pressure gets worse or comes back.
//
// Cleanly stubbed on Linux and Windows.
// ═════════════════════════════════════════════════════════════════════════════

MEM_PRESSURE_MIN_TOTAL_BYTES :: u64(512 * 1024 * 1024) // 512 MiB across Diri's agents
MEM_PRESSURE_MIN_ROW_BYTES   :: u64(64 * 1024 * 1024)  // 64 MiB minimum per listed row
MEM_PRESSURE_MAX_ROWS        :: 3
MEM_PRESSURE_RESAMPLE_SECS   :: f64(10.0)
MEM_PRESSURE_SAMPLE_CAP      :: 64

Mem_Pressure_Level :: enum u8 {
	Normal   = 0,
	Warning  = 1,
	Critical = 2,
}

Mem_Session_Sample :: struct {
	agent_id_buf:  [64]u8,
	agent_id_len:  int,
	label_buf:     [96]u8,
	label_len:     int,
	dterm_id_buf:  [32]u8,
	dterm_id_len:  int,
	logo:          Logo_Kind,
	pid:           i32,
	rss_bytes:     u64,
	can_move:      bool,
}

mem_sample_id :: proc(s: ^Mem_Session_Sample) -> string {
	return string(s.agent_id_buf[:s.agent_id_len])
}

mem_sample_label :: proc(s: ^Mem_Session_Sample) -> string {
	return string(s.label_buf[:s.label_len])
}

Mem_Row_Hit :: struct {
	agent_id_buf: [64]u8,
	agent_id_len: int,
	move_r:       Rect,
	stop_r:       Rect,
}

Mem_Pressure_State :: struct {
	started:         bool,
	level:           Mem_Pressure_Level,
	dismissed_level: Mem_Pressure_Level, // hidden until escalated or reset to Normal
	last_seq:        u32,
	last_sample_sec: f64,
	sampling:        bool,
	visible:         bool,
	total_bytes:     u64,
	rows:            [MEM_PRESSURE_MAX_ROWS]Mem_Session_Sample,
	row_count:       int,
	// Geometry from last drawn frame
	hide_r:          Rect,
	row_hits:        [MEM_PRESSURE_MAX_ROWS]Mem_Row_Hit,
	row_hit_count:   int,
}

g_mem_pressure: Mem_Pressure_State

when ODIN_OS == .Darwin && NATIVE_PLATFORM {
	foreign import mem_platform_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign mem_platform_lib {
		diri_os_mem_pressure_start    :: proc() ---
		diri_os_mem_pressure_poll     :: proc(out_seq: ^u32) -> i32 ---
		diri_os_proc_tree_rss_bytes   :: proc(root_pids: [^]i32, count: i32, out_rss_bytes: [^]u64) -> u64 ---
	}
} else {
	@(private = "file")
	diri_os_mem_pressure_start :: proc() {}
	@(private = "file")
	diri_os_mem_pressure_poll :: proc(out_seq: ^u32) -> i32 {
		if out_seq != nil do out_seq^ = 0
		return 0
	}
	@(private = "file")
	diri_os_proc_tree_rss_bytes :: proc(root_pids: [^]i32, count: i32, out_rss_bytes: [^]u64) -> u64 {
		_ = root_pids
		_ = count
		_ = out_rss_bytes
		return 0
	}
}

// ── Pure formatting, filtering, sorting & visibility logic (tested) ──────────

mem_format_bytes :: proc(bytes: u64, buf: []u8) -> string {
	mib :: u64(1024 * 1024)
	gib :: u64(1024 * 1024 * 1024)
	if bytes >= gib {
		return fmt.bprintf(buf, "%.1f GB", f64(bytes) / f64(gib))
	}
	mb := (bytes + mib / 2) / mib
	if mb < 1 && bytes > 0 do mb = 1
	return fmt.bprintf(buf, "%d MB", mb)
}

// Handles OS memory-pressure level changes: returning to Normal clears dismissal & hides the icon;
// escalating from Warning -> Critical shows it again even if Warning was dismissed.
mem_pressure_on_level :: proc(st: ^Mem_Pressure_State, next: Mem_Pressure_Level) -> (needs_sample: bool) {
	prev := st.level
	st.level = next
	if next == .Normal {
		st.dismissed_level = .Normal
		st.visible = false
		st.row_count = 0
		st.total_bytes = 0
		return false
	}
	if st.dismissed_level >= next {
		st.visible = false
		return false
	}
	return next != prev || !st.visible
}

mem_pressure_dismiss :: proc(st: ^Mem_Pressure_State) {
	st.dismissed_level = st.level
	st.visible = false
}

// Pure selection: sums total RSS across all sampled Diri agent sessions, checks significance
// threshold and dismiss state, filters rows >= 64 MiB, sorts descending by RSS (tie-break by
// label), and keeps the top `len(out)` (up to MEM_PRESSURE_MAX_ROWS).
mem_pressure_select_rows :: proc(
	samples: []Mem_Session_Sample,
	level: Mem_Pressure_Level,
	dismissed_level: Mem_Pressure_Level,
	out: []Mem_Session_Sample,
) -> (count: int, total_bytes: u64, show: bool) {
	if level == .Normal || dismissed_level >= level || len(samples) == 0 || len(out) == 0 {
		return 0, 0, false
	}
	for s in samples do total_bytes += s.rss_bytes
	if total_bytes < MEM_PRESSURE_MIN_TOTAL_BYTES {
		return 0, total_bytes, false
	}

	// Copy qualifying rows into a temporary buffer and insertion-sort descending by RSS.
	tmp := make([dynamic]Mem_Session_Sample, 0, len(samples), context.temp_allocator)
	for s in samples {
		if s.rss_bytes >= MEM_PRESSURE_MIN_ROW_BYTES do append(&tmp, s)
	}
	for i in 1 ..< len(tmp) {
		key := tmp[i]
		j := i - 1
		for j >= 0 {
			less := tmp[j].rss_bytes < key.rss_bytes ||
				(tmp[j].rss_bytes == key.rss_bytes && mem_sample_label(&tmp[j]) > mem_sample_label(&key))
			if !less do break
			tmp[j + 1] = tmp[j]
			j -= 1
		}
		tmp[j + 1] = key
	}

	count = min(len(tmp), min(len(out), MEM_PRESSURE_MAX_ROWS))
	for i in 0 ..< count do out[i] = tmp[i]
	return count, total_bytes, count > 0
}

// ── Background sampling (runs ONLY on macOS Warning/Critical pressure) ───────

@(private = "file")
Mem_Sample_Job :: struct {
	items: [MEM_PRESSURE_SAMPLE_CAP]Mem_Session_Sample,
	count: int,
	sock:  string, // heap copy of g_dterm_sock if needed
}

@(private = "file")
g_mem_job: Mem_Sample_Job

mem_pressure_init :: proc() {
	if g_mem_pressure.started do return
	g_mem_pressure.started = true
	when ODIN_OS == .Darwin && NATIVE_PLATFORM {
		diri_os_mem_pressure_start()
	}
}

// Called once per frame on the main thread. Zero overhead when pressure is Normal (single atomic load).
mem_pressure_tick :: proc(app: ^App_State) {
	when !(ODIN_OS == .Darwin && NATIVE_PLATFORM) {
		_ = app
		return
	}
	if !g_mem_pressure.started do return
	seq: u32
	raw_lvl := diri_os_mem_pressure_poll(&seq)
	lvl := Mem_Pressure_Level(clamp(raw_lvl, 0, 2))
	if lvl == .Normal && g_mem_pressure.level == .Normal do return // fast path: normal pressure

	needs_sample := false
	if lvl != g_mem_pressure.level || seq != g_mem_pressure.last_seq {
		g_mem_pressure.last_seq = seq
		needs_sample = mem_pressure_on_level(&g_mem_pressure, lvl)
	} else if lvl != .Normal && g_mem_pressure.visible && app.elapsed_sec - g_mem_pressure.last_sample_sec >= MEM_PRESSURE_RESAMPLE_SECS {
		needs_sample = true
	}

	if needs_sample && !g_mem_pressure.sampling {
		mem_pressure_start_sample(app)
	}
}

@(private = "file")
mem_session_label_and_logo :: proc(app: ^App_State, a: ^Agent_Thread) -> (label: string, logo: Logo_Kind) {
	kind := row_kind(a)
	title := agent_title(a, app.locale)
	if kind == .Chat {
		if st := move_chat_thread(app, a); st != nil {
			spec := model_spec_by_id(st.model_id)
			logo = spec.logo_id
			if len(title) > 0 do return title, logo
			return len(spec.short) > 0 ? spec.short : spec.label, logo
		}
		return len(title) > 0 ? title : "Chat", .None
	}
	if td := row_terminal(a); td != nil {
		logo = tui_agent_logo_id(td.agent)
		name := tui_agent_display_name(td.agent)
		if len(title) > 0 && title != name {
			return fmt.tprintf("%s — %s", name, title), logo
		}
		return name, logo
	}
	return len(title) > 0 ? title : "Session", .None
}

@(private = "file")
mem_pressure_start_sample :: proc(app: ^App_State) {
	j := &g_mem_job
	j.count = 0
	need_dterm := false
	has_remote := len(g_remote.hosts) > 0

	for i in 0 ..< app.agent_count {
		if j.count >= MEM_PRESSURE_SAMPLE_CAP do break
		a := &app.agents[i]
		if a.archived do continue
		kind := row_kind(a)
		if kind != .Chat && kind != .Terminal do continue
		if remote_agent_is(a) do continue // remote sessions consume RAM on the remote host

		pid: i32 = 0
		dterm_id := ""
		if kind == .Chat {
			st := move_chat_thread(app, a)
			if st == nil || len(st.host) > 0 || st.live_pid <= 0 do continue
			pid = st.live_pid
		} else {
			if ts := app_term_for_agent(app, i); ts != nil && ts.pid > 0 {
				pid = ts.pid
			} else if did := row_dterm_id(a); len(did) > 0 {
				dterm_id = did
				need_dterm = true
			} else {
				continue
			}
		}

		s := &j.items[j.count]
		s^ = {}
		ws_set(s.agent_id_buf[:], &s.agent_id_len, agent_id(a))
		lbl, logo := mem_session_label_and_logo(app, a)
		ws_set(s.label_buf[:], &s.label_len, lbl)
		ws_set(s.dterm_id_buf[:], &s.dterm_id_len, dterm_id)
		s.logo = logo
		s.pid = pid
		s.can_move = has_remote && move_source_machine(app, a) == 0
		j.count += 1
	}

	if j.count == 0 {
		g_mem_pressure.visible = false
		g_mem_pressure.row_count = 0
		g_mem_pressure.total_bytes = 0
		return
	}

	h := runtime.heap_allocator()
	delete(j.sock, h)
	j.sock = need_dterm && len(g_dterm_sock) > 0 ? strings.clone(g_dterm_sock, h) : ""
	g_mem_pressure.sampling = true
	g_mem_pressure.last_sample_sec = app.elapsed_sec
	diri_os_dispatch_async_bg(mem_sample_work, mem_sample_done, nil)
}

@(private = "file")
mem_sample_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_mem_job
	if len(j.sock) > 0 {
		reply := dterm_request(j.sock, `{"op":"term_list"}`, context.temp_allocator)
		if v, err := json.parse(transmute([]u8)reply, allocator = context.temp_allocator); err == .None {
			if root, is_o := v.(json.Object); is_o {
				if arr, is_a := root["terms"].(json.Array); is_a {
					for e in arr {
						o := e.(json.Object) or_continue
						if !json_obj_bool(o, "running", false) do continue
						tid := json_obj_str(o, "id", "")
						tpid := i32(json_obj_i64(o, "pid", 0))
						if tpid <= 0 || len(tid) == 0 do continue
						for i in 0 ..< j.count {
							if j.items[i].pid <= 0 && string(j.items[i].dterm_id_buf[:j.items[i].dterm_id_len]) == tid {
								j.items[i].pid = tpid
							}
						}
					}
				}
			}
		}
	}

	pids: [MEM_PRESSURE_SAMPLE_CAP]i32
	rss: [MEM_PRESSURE_SAMPLE_CAP]u64
	for i in 0 ..< j.count do pids[i] = j.items[i].pid
	_ = diri_os_proc_tree_rss_bytes(&pids[0], i32(j.count), &rss[0])
	for i in 0 ..< j.count do j.items[i].rss_bytes = rss[i]
}

@(private = "file")
mem_sample_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_mem_job
	st := &g_mem_pressure
	st.sampling = false
	delete(j.sock, runtime.heap_allocator())
	j.sock = ""

	n, total, show := mem_pressure_select_rows(j.items[:j.count], st.level, st.dismissed_level, st.rows[:])
	st.row_count = n
	st.total_bytes = total
	st.visible = show
	diri_os_request_render()
}

// ── UI: footer icon and its popover ──────────────────────────────────────────

MEM_POP_W     :: f32(300.0)
MEM_POP_HDR_H :: f32(36.0)
MEM_POP_ROW_H :: f32(30.0)
MEM_POP_PAD   :: f32(6.0)

// The icon's place, left of the gear, taken from the right of the usage summary.
mem_pressure_layout :: proc(sg: ^Sidebar_Geom) {
	if !g_mem_pressure.visible || g_mem_pressure.row_count <= 0 do return
	s := sg.settings_r
	sg.mem_r = Rect{s.x - s.w - 2, s.y, s.w, s.h}
	sg.usage_r.w = max(0, sg.mem_r.x - 4 - sg.usage_r.x)
}

mem_level_color :: proc(level: Mem_Pressure_Level) -> Color {
	return level == .Critical ? rgba_hex(0xEF4444) : rgba_hex(0xF59E0B)
}

mem_level_title :: proc(level: Mem_Pressure_Level, loc: Locale) -> string {
	return tr(loc, level == .Critical ? .Mem_Critical : .Mem_Low)
}

mem_pressure_draw_icon :: proc(dl: ^Draw_List, app: ^App_State, sg: ^Sidebar_Geom, th: ^Theme, mx, my: f32, blocked, tip_clear: bool) {
	r := sg.mem_r
	if r.w <= 0 do return
	open := behavior_is_open(&app.beh, ID_MEM_POPOVER)
	hov := !blocked && rect_contains(r, mx, my)
	if hov || open do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	draw_ui_icon(dl, .Alert_Circle, r.x + r.w * 0.5, r.y + r.h * 0.5, 14.0, mem_level_color(g_mem_pressure.level))
	tip_hov(hov && !open && tip_clear, r, mem_level_title(g_mem_pressure.level, app.locale))
}

// Above the footer, on the usage popover's left edge.
mem_pressure_popup_rect :: proc(sg: ^Sidebar_Geom, width, height: f32) -> Rect {
	if sg.mem_r.w <= 0 do return {}
	h := MEM_POP_HDR_H + f32(g_mem_pressure.row_count) * MEM_POP_ROW_H + MEM_POP_PAD
	return anchor_popup(Rect{sg.usage_r.x, sg.mem_r.y, sg.mem_r.w, sg.mem_r.h}, min(MEM_POP_W, width - 20), h, width, height)
}

// Follows the list's height, and closes with the icon when memory is fine again.
mem_pressure_sync_popup :: proc(app: ^App_State, r: Rect) {
	if r.w > 0 {
		behavior_set_overlay_bounds(&app.beh, ID_MEM_POPOVER, r)
		return
	}
	if top, ok := behavior_top_overlay(&app.beh); ok && top.id == ID_MEM_POPOVER do behavior_dismiss_top(&app.beh)
}

mem_pressure_draw_popup :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, r: Rect, scale, mx, my: f32, is_top: bool) {
	st := &g_mem_pressure
	st.row_hit_count = 0
	st.hide_r = {}
	if r.w <= 0 do return
	blocked := !is_top
	loc := app.locale

	pr := rect_scale_center(r, scale)
	glass := glass_enabled()
	tok: Glass_Token
	if glass {
		tok = glass_surface_begin(dl, GLASS_ID_POPOVER, pr, 14.0)
	} else {
		draw_surface(dl, pr, 4, 14.0, th, 2)
	}
	defer if glass do glass_surface_end(dl, tok)
	old := clip_push(dl, pr)
	defer dl.clip = old

	hdr_r := Rect{r.x, r.y + 2, r.w, MEM_POP_HDR_H - 2}
	hide := tr(loc, .Mem_Hide)
	hide_w := measure_text(hide, 11.5, .Medium) + 16.0
	st.hide_r = Rect{r.x + r.w - 12 - hide_w, hdr_r.y + (hdr_r.h - 22) * 0.5, hide_w, 22}
	hhov := !blocked && rect_contains(st.hide_r, mx, my)
	if hhov do draw_rect(dl, st.hide_r, th.hover_fill, 6.0)
	draw_text_center(dl, hide, st.hide_r, 11.5, hhov ? th.text : th.text_muted, .Medium)

	title_x := r.x + 14
	draw_text_ellipsized(dl, mem_level_title(st.level, loc), title_x, hdr_r, st.hide_r.x - 6 - title_x, 12.5, th.text, .Medium)

	has_remote := len(g_remote.hosts) > 0 && !move_busy()
	stop_lbl, move_lbl := tr(loc, .Mem_Stop), tr(loc, .Mem_Move)
	ry := r.y + MEM_POP_HDR_H
	for i in 0 ..< st.row_count {
		s := &st.rows[i]
		row_r := Rect{r.x + 8, ry, r.w - 16, MEM_POP_ROW_H}

		// Right-aligned quiet actions: [Move] [Stop]
		stop_w := measure_text(stop_lbl, 11.5, .Medium) + 16.0
		stop_r := Rect{row_r.x + row_r.w - stop_w - 4, row_r.y + 4, stop_w, 22.0}
		shov := !blocked && rect_contains(stop_r, mx, my)
		if shov {
			red := rgba_hex(0xEF4444)
			draw_rect(dl, stop_r, Color{red[0], red[1], red[2], th.dark ? 0.16 : 0.10}, 6.0)
		}
		draw_text_center(dl, stop_lbl, stop_r, 11.5, shov ? rgba_hex(0xEF4444) : th.text_muted, .Medium)

		move_r: Rect
		right_limit := stop_r.x - 6
		if has_remote && s.can_move {
			move_w := measure_text(move_lbl, 11.5, .Medium) + 18.0
			move_r = Rect{stop_r.x - move_w - 4, row_r.y + 4, move_w, 22.0}
			mhov := !blocked && rect_contains(move_r, mx, my)
			mfill := mhov ? th.hover_fill : th.surfaces[3]
			mbd := mhov ? th.border_strong : th.border
			draw_rect(dl, move_r, mfill, 6.0, mbd, 1.0)
			draw_text_center(dl, move_lbl, move_r, 11.5, mhov ? th.text : th.text_secondary, .Medium)
			right_limit = move_r.x - 8
		}

		// Left: agent logo + session label + "· 1.4 GB"
		if s.logo != .None {
			draw_agent_logo(dl, s.logo, row_r.x + 12, row_r.y + row_r.h * 0.5, 13.0, agent_logo_tint(s.logo, th))
		} else {
			draw_ui_icon(dl, .Terminal_Square, row_r.x + 12, row_r.y + row_r.h * 0.5, 12.5, th.text_muted)
		}
		rbuf: [24]u8
		rss_str := mem_format_bytes(s.rss_bytes, rbuf[:])
		dot_rss := fmt.tprintf(" · %s", rss_str)
		rss_w := measure_text(dot_rss, 11.5, .Tabular)
		lbl_x := row_r.x + 26
		lbl_max := max(40.0, right_limit - lbl_x - rss_w - 4)
		lbl_drawn := draw_text_ellipsized(dl, mem_sample_label(s), lbl_x, row_r, lbl_max, 12.0, th.text, .Regular)
		draw_text_centered_y(dl, dot_rss, lbl_x + lbl_drawn, row_r, 11.5, th.text_muted, .Tabular)

		hit := &st.row_hits[st.row_hit_count]
		hit^ = {move_r = move_r, stop_r = stop_r}
		ws_set(hit.agent_id_buf[:], &hit.agent_id_len, mem_sample_id(s))
		st.row_hit_count += 1
		ry += MEM_POP_ROW_H
	}
}

@(private = "file")
mem_stop_session_by_id :: proc(app: ^App_State, id: string) {
	idx := find_agent_idx_by_id(app, id)
	if idx < 0 do return
	a := &app.agents[idx]
	if row_kind(a) == .Chat {
		stop_session_at(app, idx)
	} else if row_kind(a) == .Terminal {
		if _, open := row_term_slot(a); !open && len(g_dterm_sock) > 0 && len(row_dterm_id(a)) > 0 {
			_ = ensure_terminal_spawned(app, idx)
		}
		row_release(app, a)
	}
}

// A click inside the popover: Hide, a row's Move (machine_move.odin's target picker) or its Stop.
mem_pressure_click :: proc(app: ^App_State, width, height, x, y: f32) {
	st := &g_mem_pressure
	if rect_contains(st.hide_r, x, y) {
		mem_pressure_dismiss(st)
		behavior_dismiss_top(&app.beh)
		return
	}

	for i in 0 ..< st.row_hit_count {
		h := &st.row_hits[i]
		id := string(h.agent_id_buf[:h.agent_id_len])
		if h.move_r.w > 0 && rect_contains(h.move_r, x, y) {
			idx := find_agent_idx_by_id(app, id)
			if idx >= 0 && !move_busy() {
				behavior_dismiss_top(&app.beh) // the picker takes the popover's place
				app.ctx_menu = Ctx_Menu_State{
					target_kind = .Move_Targets,
					target_idx  = idx,
					pos_x       = h.move_r.x,
					pos_y       = h.move_r.y + h.move_r.h + 4,
				}
				items: [CTX_MENU_MAX]Ctx_Menu_Item
				cnt := build_ctx_menu_items(app, &items)
				if cnt > 0 {
					ctx_w := f32(210.0)
					ctx_h := f32(cnt) * 30.0 + 12.0
					ctx_x := clamp(app.ctx_menu.pos_x, 8.0, max(8.0, width - ctx_w - 8.0))
					ctx_y := clamp(app.ctx_menu.pos_y, 8.0, max(8.0, height - ctx_h - 8.0))
					if behavior_open_overlay(&app.beh, Overlay_Layer{
						id           = ID_CONTEXT_MENU,
						kind         = .Dropdown,
						bounds       = Rect{ctx_x, ctx_y, ctx_w, ctx_h},
						roving_count = i32(cnt),
						roving_index = 0,
					}) {
						trigger_overlay_entrance(app)
					}
				}
			}
			return
		}
		if h.stop_r.w > 0 && rect_contains(h.stop_r, x, y) {
			mem_stop_session_by_id(app, id)
			// Remove stopped row immediately so the list reflects the action without waiting.
			for j in 0 ..< st.row_count {
				if mem_sample_id(&st.rows[j]) == id {
					if st.total_bytes >= st.rows[j].rss_bytes {
						st.total_bytes -= st.rows[j].rss_bytes
					}
					for k := j; k + 1 < st.row_count; k += 1 do st.rows[k] = st.rows[k + 1]
					st.row_count -= 1
					break
				}
			}
			if st.row_count == 0 do st.visible = false
			return
		}
	}
}
