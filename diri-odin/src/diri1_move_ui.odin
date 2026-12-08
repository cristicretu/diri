package diri

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

// "Move from Diri 1.0": one row in Settings › General, one sheet that says exactly what will
// happen, one button. Moving imports what isn't here yet (chats, projects, notes, schedules),
// pauses 1.0's running schedules through 1.0's own socket and resumes Odin's copies. Diri 1.0
// stays open and its running agents keep going. "Move back" undoes the schedule part.
// The work (diri1_schedules.odin) runs off the main thread; the sheet only reads its result.

D1m_Stage :: enum u8 {
	Closed,
	Loading,
	Ready,
	Working,
	Done,
}

D1m_State :: struct {
	stage:      D1m_Stage,
	arena:      virtual.Arena,
	arena_ok:   bool,
	plan:       D1_Plan,
	back:       bool, // the sheet is "Move back"
	result:     string,
	ops:        [dynamic]string, // lines for Odin's daemon, sent on the main thread
	wl_plan:    Wl_Plan,
	notes_added: int,
	// Geometry from the last frame
	sheet_r, ok_r, cancel_r: Rect,
	// Settings row
	row_btn_r:  Rect,
	checked:    bool,
	has_d1:     bool,
	moved:      bool,
	// Launch import of schedules
	auto_done:  bool,
	auto_lines: [dynamic]string,
	// Renders and tests: never touch the network or the disk
	fixture:    bool,
}

g_d1m: D1m_State

d1m_dir :: proc() -> string {
	if v, ok := os.lookup_env("DIRIJOR_APP_SUPPORT", context.temp_allocator); ok && len(v) > 1 && v[0] == '/' do return strings.trim_right(v, "/")
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	return fmt.tprintf("%s/Library/Application Support/Dirijor", home)
}

d1m_sock :: proc() -> string {
	return fmt.tprintf("%s/daemon.sock", d1m_dir())
}

d1m_alloc :: proc() -> runtime.Allocator {
	if !g_d1m.arena_ok {
		_ = virtual.arena_init_growing(&g_d1m.arena)
		g_d1m.arena_ok = true
	}
	return virtual.arena_allocator(&g_d1m.arena)
}

d1m_reset :: proc() {
	if g_d1m.arena_ok do free_all(d1m_alloc())
	g_d1m.plan = {}
	g_d1m.ops = nil
	g_d1m.result = ""
	g_d1m.notes_added = 0
}

// ── Opening ─────────────────────────────────────────────────────────────────

d1m_open :: proc(app: ^App_State) {
	if g_d1m.stage == .Working do return
	d1m_reset()
	g_d1m.stage = .Loading
	if g_d1m.fixture do return
	diri_os_dispatch_async_bg(d1m_plan_work, d1m_plan_done, nil)
	diri_os_request_render()
}

@(private = "file")
d1m_plan_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_d1m.plan = d1_plan_make(d1m_dir(), d1m_sock(), diri_data_dir(context.temp_allocator), d1m_alloc())
}

@(private = "file")
d1m_plan_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	if g_d1m.stage == .Loading {
		g_d1m.stage = .Ready
		g_d1m.back = len(g_d1m.plan.moved_ids) > 0
		g_d1m.moved = g_d1m.back
	}
	diri_os_request_render()
}

// ── Moving ──────────────────────────────────────────────────────────────────

d1m_confirm :: proc(app: ^App_State) {
	if g_d1m.stage != .Ready || !app.client.connected do return
	g_d1m.stage = .Working
	if g_d1m.back {
		// Odin's copies stop first, so the two apps never both run one.
		ops := make([dynamic]string, context.temp_allocator)
		d1_move_back_ops(g_d1m.plan.moved_ids, &ops, context.temp_allocator)
		for l in ops do _ = daemon_client_write_line(&app.client, l)
		diri_os_dispatch_async_bg(d1m_back_work, d1m_back_done, nil)
	} else {
		diri_os_dispatch_async_bg(d1m_move_work, d1m_move_done, nil)
	}
	diri_os_request_render()
}

@(private = "file")
d1m_move_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	al := d1m_alloc()
	g_d1m.ops = make([dynamic]string, al)
	moved, failed := d1_move_forward(&g_d1m.plan, d1m_sock(), diri_data_dir(context.temp_allocator), &g_d1m.ops, al)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	g_d1m.wl_plan = wl_plan_scan_diri1(home)
	if len(g_d1m.wl_plan.diri1_notes) > 0 do g_d1m.notes_added = wl_import_notes(g_d1m.wl_plan.diri1_notes[:], "")
	switch {
	case len(failed) > 0:
		g_d1m.result = fmt.aprintf("Moved %d. Diri 1.0 didn't pause %s, so it still runs there.", moved, strings.join(failed[:], ", ", context.temp_allocator), allocator = al)
	case moved == 0:
		g_d1m.result = "Everything from Diri 1.0 is here."
	case:
		g_d1m.result = fmt.aprintf("%d %s now run here. Diri 1.0 stays open.", moved, moved == 1 ? "schedule" : "schedules", allocator = al)
	}
}

@(private = "file")
d1m_move_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	app := &g_app
	// Chats and projects through the same importer the launch uses (it skips what is here).
	wl_marker_set(wl_diri1_off_path(), false)
	_ = apply_diri1_migration_scan(app, &g_d1m.wl_plan.diri1, mark_persisted = false)
	app.diri1_migrated_once = true
	for h in g_d1m.wl_plan.diri1_hosts do if remote_host_index(h) < 0 do _ = remote_add_host(h)
	if app.client.connected do persist_onboarding_to_daemon(app)
	wl_plan_destroy(&g_d1m.wl_plan)
	for l in g_d1m.ops do _ = daemon_client_write_line(&app.client, l)
	g_d1m.moved = len(d1_move_load(diri_data_dir(context.temp_allocator))) > 0
	g_d1m.stage = .Done
	diri_os_request_render()
}

@(private = "file")
d1m_back_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	n, err := d1_move_back_finish(d1m_sock(), diri_data_dir(context.temp_allocator), g_d1m.plan.moved_ids)
	al := d1m_alloc()
	if len(err) > 0 {
		g_d1m.result = fmt.aprintf("They're paused here. Diri 1.0 didn't start them again: %s.", err, allocator = al)
	} else {
		g_d1m.result = fmt.aprintf("%d %s run in Diri 1.0 again.", n, n == 1 ? "schedule" : "schedules", allocator = al)
	}
}

@(private = "file")
d1m_back_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_d1m.moved = len(d1_move_load(diri_data_dir(context.temp_allocator))) > 0
	g_d1m.stage = .Done
	diri_os_request_render()
}

// ── Schedules at launch ─────────────────────────────────────────────────────

// First schedule state from the daemon: bring 1.0's schedules over (paused) if there are new
// ones. Read-only on 1.0's side; the daemon skips ids it already has.
d1_sched_auto_import :: proc() {
	when ODIN_TEST do return
	if g_d1m.auto_done || wl.headless || g_d1m.fixture do return
	g_d1m.auto_done = true
	if wl_diri1_import_off() do return
	diri_os_dispatch_async_bg(d1m_auto_work, d1m_auto_done, nil)
}

@(private = "file")
d1m_auto_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	dir := d1m_dir()
	list := d1_sched_read_db(fmt.tprintf("%s/%s", dir, D1_SCHED_DB), context.temp_allocator)
	if len(list) == 0 do return
	p := D1_Plan{list = list, hosts = d1_read_hosts(dir, context.temp_allocator)}
	d1_plan_import_lines(&p, &g_d1m.auto_lines, runtime.heap_allocator())
}

@(private = "file")
d1m_auto_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	for l in g_d1m.auto_lines {
		_ = daemon_client_write_line(&g_app.client, l)
		delete(l, runtime.heap_allocator())
	}
	delete(g_d1m.auto_lines)
	g_d1m.auto_lines = nil
}

// ── Settings › General row ──────────────────────────────────────────────────

d1m_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y, pw: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	g_d1m.row_btn_r = {}
	if !g_d1m.checked {
		g_d1m.checked = true
		g_d1m.has_d1 = g_d1m.fixture || os.exists(d1m_dir())
		g_d1m.moved = len(d1_move_load(diri_data_dir(context.temp_allocator))) > 0
	}
	if !g_d1m.has_d1 do return 0
	draw_rect(dl, Rect{px, y - 13, pw, 1}, th.border)
	draw_text_ellipsized(dl, "Diri 1.0", px, Rect{px, y + 7, pw - 200, 20}, pw - 200, 13.5, th.text, .Regular)
	lbl := g_d1m.moved ? "Move back" : "Move from Diri 1.0"
	bw := measure_text(lbl, 12.5, .Regular) + 28
	r := Rect{px + pw - bw, y + 2, bw, 30}
	g_d1m.row_btn_r = r
	draw_ff_button(dl, r, lbl, .Outline, th, .Compact, live && rect_contains(r, mx, my), false, false)
	return SETTINGS_ROW_PITCH
}

d1m_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_d1m.row_btn_r.w <= 0 || !rect_contains(g_d1m.row_btn_r, x, y) do return false
	d1m_open(app)
	return true
}

// ── The sheet ───────────────────────────────────────────────────────────────

D1M_W :: f32(520)

d1m_is_open :: proc() -> bool {return g_d1m.stage != .Closed}

d1m_close :: proc() {
	if g_d1m.stage == .Working do return
	g_d1m.stage = .Closed
	diri_os_request_render()
}

d1m_event :: proc(app: ^App_State, ev: Event) -> bool {
	if !d1m_is_open() do return false
	#partial switch ev.kind {
	case .Key_Down:
		if ev.key == .Escape do d1m_close()
		if ev.key == .Enter {
			if g_d1m.stage == .Done do d1m_close()
			else if g_d1m.ok_r.w > 0 do d1m_confirm(app)
		}
		return true
	case .Text, .Scroll:
		return true
	case .Mouse_Down:
		if g_d1m.ok_r.w > 0 && rect_contains(g_d1m.ok_r, ev.x, ev.y) {
			if g_d1m.stage == .Done do d1m_close()
			else do d1m_confirm(app)
		} else if g_d1m.cancel_r.w > 0 && rect_contains(g_d1m.cancel_r, ev.x, ev.y) {
			d1m_close()
		} else if !rect_contains(g_d1m.sheet_r, ev.x, ev.y) {
			d1m_close()
		}
		return true
	}
	return false
}

@(private = "file")
D1m_Line :: struct {
	name, detail: string,
}

d1m_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height: f32) -> bool {
	g_d1m.ok_r = {}
	g_d1m.cancel_r = {}
	if !d1m_is_open() do return false
	p := &g_d1m.plan
	mx, my := app.mouse_x, app.mouse_y
	pad: f32 = 28
	cw := D1M_W - pad * 2

	// What the sheet says, built first so it can be sized.
	title := g_d1m.back ? "Move back to Diri 1.0" : "Move from Diri 1.0"
	paras := make([dynamic]string, context.temp_allocator)
	head := ""
	rows := make([dynamic]D1m_Line, context.temp_allocator)
	head2 := ""
	rows2 := make([dynamic]D1m_Line, context.temp_allocator)
	ok_lbl := ""
	switch g_d1m.stage {
	case .Closed:
	case .Loading:
		append(&paras, "Looking at Diri 1.0…")
	case .Working:
		append(&paras, g_d1m.back ? "Moving back…" : "Moving…")
	case .Done:
		append(&paras, g_d1m.result)
		ok_lbl = "Done"
	case .Ready:
		if g_d1m.back {
			head = "These schedules pause here and run in Diri 1.0 again:"
			for id in p.moved_ids {
				for &s in p.list do if s.id == id do append(&rows, D1m_Line{s.title, d1m_label(&s)})
			}
			append(&paras, "Chats, projects and notes stay here.")
			ok_lbl = p.live ? "Move back" : ""
		} else {
			append(&paras, "Chats, projects and notes from Diri 1.0 that aren't here yet are added.")
			if len(p.to_move) > 0 {
				head = "These schedules stop in Diri 1.0 and run here instead:"
				for i in p.to_move do append(&rows, D1m_Line{p.list[i].title, d1m_label(&p.list[i])})
			} else {
				head = "Diri 1.0 has no running schedules."
			}
			if len(p.cant) > 0 {
				head2 = "These keep running in Diri 1.0:"
				for c in p.cant do append(&rows2, D1m_Line{c.title, fmt.tprintf("Can't move: %s", c.why)})
			}
			append(&paras, "Diri 1.0 stays open. Agents working there keep going until they finish.")
			ok_lbl = p.live ? "Move" : ""
		}
		if !p.live do append(&paras, "Open Diri 1.0 first. It has to be running to change its schedules.")
	}

	// Size
	line_h: f32 = 19
	row_h: f32 = 30
	h := pad + 30
	if len(head) > 0 do h += line_h + 8 + f32(len(rows)) * row_h + 10
	if len(head2) > 0 do h += line_h + 8 + f32(len(rows2)) * row_h + 10
	for s in paras do h += d1m_wrapped_h(s, cw, line_h) + 10
	h += 18 + 32 + pad
	h = min(h, height - 60)
	sr := Rect{(width - D1M_W) * 0.5, max(30, (height - h) * 0.5), D1M_W, h}
	g_d1m.sheet_r = sr

	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	draw_surface(dl, sr, 5, 16.0, th, 3)
	old := clip_push(dl, sr)
	defer dl.clip = old
	x := sr.x + pad
	y := sr.y + pad
	draw_text(dl, title, x, y + 16, 17, th.text, .Medium)
	y += 30 + 8

	// Imports first, then the schedules, then what doesn't change.
	pi := 0
	if g_d1m.stage == .Ready && !g_d1m.back && len(paras) > 0 {
		y += draw_text_wrapped(dl, paras[0], x, y, cw, 13.5, line_h, th.text_secondary, .Regular) + 10
		pi = 1
	}
	draw_rows :: proc(dl: ^Draw_List, th: ^Theme, label: string, rows: []D1m_Line, x, y_in, cw, line_h, row_h: f32) -> f32 {
		y := y_in
		if len(label) == 0 do return y
		draw_text_ellipsized(dl, label, x, Rect{x, y, cw, line_h}, cw, 13.5, th.text_secondary, .Regular)
		y += line_h + 8
		for r in rows {
			rr := Rect{x, y, cw, row_h}
			draw_ui_icon(dl, .Clock, x + 7, y + row_h * 0.5, 12, th.text_muted)
			nw := min(measure_text(r.name, 13.5, .Regular) + 4, cw * 0.55)
			draw_text_ellipsized(dl, r.name, x + 22, rr, nw, 13.5, th.text, .Regular)
			dx := x + 22 + nw + 12
			draw_text_ellipsized(dl, r.detail, dx, rr, max(0, x + cw - dx), 12.5, th.text_muted, .Regular)
			y += row_h
		}
		return y + 10
	}
	y = draw_rows(dl, th, head, rows[:], x, y, cw, line_h, row_h)
	y = draw_rows(dl, th, head2, rows2[:], x, y, cw, line_h, row_h)
	for s in paras[pi:] {
		y += draw_text_wrapped(dl, s, x, y, cw, 13.5, line_h, th.text_secondary, .Regular) + 10
	}

	// One action, and a way out.
	by := sr.y + sr.h - pad - 32
	bx := sr.x + sr.w - pad
	if len(ok_lbl) > 0 {
		w := measure_text(ok_lbl, 13, .Medium) + 36
		r := Rect{bx - w, by, w, 32}
		g_d1m.ok_r = r
		draw_ff_button(dl, r, ok_lbl, .Primary, th, .Compact, rect_contains(r, mx, my), false, false)
		bx -= w + 8
	}
	if g_d1m.stage == .Ready || g_d1m.stage == .Loading {
		lbl := len(ok_lbl) > 0 ? "Cancel" : "Close"
		w := measure_text(lbl, 13, .Regular) + 32
		r := Rect{bx - w, by, w, 32}
		g_d1m.cancel_r = r
		draw_ff_button(dl, r, lbl, .Ghost, th, .Compact, rect_contains(r, mx, my), false, false)
	}
	return false
}

@(private = "file")
d1m_wrapped_h :: proc(s: string, w, line_h: f32) -> f32 {
	buf: [32]Wrapped_Line
	return f32(max(1, wrap_text_lines(s, w, 13.5, .Regular, buf[:]))) * line_h
}

@(private = "file")
d1m_label :: proc(s: ^D1_Sched) -> string {
	r, ok, _ := d1_sched_rule(s)
	if !ok do return ""
	return sched_rule_label(r, SCHED_LOCAL_ZONE)
}
