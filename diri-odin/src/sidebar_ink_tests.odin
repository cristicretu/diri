#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// Every mark of a sidebar row, measured in the picture: the real app_frame under every skin, rendered once
// whole and once without the mark, so what is compared is the mark and what is under it, whoever drew
// either. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

foreign import sidebar_ink_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign sidebar_ink_test_lib {
	diri_os_headless_quad_acquire :: proc(out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_submit_async :: proc(slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_finish :: proc(handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
}

@(private = "file") INK_W :: f32(1100)
@(private = "file") INK_H :: f32(980)
@(private = "file") INK_MIN :: f32(3.0) // WCAG 1.4.11, graphical objects
@(private = "file") INK_ROUNDING :: f32(0.05) // 8 bits a channel, and the edge of a thin stroke

@(private = "file")
Ink_Row :: struct {
	id, title, model: string,
	status:           Thread_Status,
	pr:               Pr_State,
	checks:           Pr_Checks_State,
	linked, term:     bool,
	parent:           string,
}

@(private = "file", rodata)
INK_ROWS := [?]Ink_Row{
	{id = "i-claude", title = "Idle Claude", model = "claude-opus-5-5"},
	{id = "i-gemini", title = "Idle Gemini", model = "gemini-3.1-pro-high"},
	{id = "i-kid", title = "Its helper", model = "gemini-3.1-pro-high", parent = "i-claude", status = .Completed},
	{id = "i-codex", title = "Idle Codex", model = "gpt-6.2-sol"},
	{id = "i-merged", title = "Merged", model = "gemini-3.1-pro-high", pr = .Merged},
	{id = "i-pass", title = "PR passing", model = "claude-opus-5-5", linked = true, pr = .Open, checks = .Passing},
	{id = "i-pend", title = "PR pending", model = "claude-opus-5-5", linked = true, pr = .Open, checks = .Pending},
	{id = "i-fail", title = "PR failing", model = "claude-opus-5-5", linked = true, pr = .Open, checks = .Failing},
	{id = "i-open", title = "PR open", model = "claude-opus-5-5", linked = true, pr = .Open},
	{id = "i-done", title = "Done", model = "gpt-6.2-sol", status = .Completed},
	{id = "i-appr", title = "Approval", model = "claude-opus-5-5", status = .Pending_Approval},
	{id = "i-input", title = "Input", model = "claude-opus-5-5", status = .Awaiting_Input, term = true},
	{id = "i-error", title = "Error", model = "gemini-3.1-pro-high", status = .Failed},
	{id = "i-work", title = "Working", model = "claude-opus-5-5", status = .Working},
	{id = "i-conn", title = "Starting", model = "gemini-3.1-pro-high", status = .Connecting},
	{id = "i-left", title = "Left on", model = "claude-opus-5-5", status = .Left_On},
}

// What a plugin may bring: a colour under everything, a dark one, and one that is neither light nor dark.
@(private = "file")
INK_PLUGINS := [?][2]string{
	{"ink-red", `{"name":"Ink Red","dark":true,"materials":{"chrome":"flat","button":"classic_3d_bevel","selection":"classic_solid"},"radii":{"row":0},
		"colors":{"chrome_bg":"#B3261E","canvas_bg":"#FFFFFF","text":"#FFFFFF","text_secondary":"#FFFFFF","text_muted":"#FFE9E7","selection_top":"#FFE1DE","selection_bot":"#FFE1DE","selection_fg":"#2A0503"}}`},
	{"ink-night", `{"name":"Ink Night","dark":true,"materials":{"chrome":"aqua_pinstripe","button":"aqua_gel","selection":"full_row_gloss"},"radii":{"row":3},"metrics":{"idle_logo_alpha":0.3},
		"colors":{"chrome_bg":"#12161C","pinstripe_hi":"#161B22","pinstripe_lo":"#0F1318","canvas_bg":"#0B0E12","text":"#F0F3F6","text_secondary":"#C3CBD4","text_muted":"#96A1AD","selection_top":"#F2B84B","selection_bot":"#E09A1C","selection_fg":"#1A1200"}}`},
	{"ink-grey", `{"name":"Ink Grey","materials":{"chrome":"flat"},
		"colors":{"chrome_bg":"#8E8E8E","canvas_bg":"#FFFFFF","text":"#000000","text_secondary":"#101010","text_muted":"#161616","active_fill":"#B9B9B9","hover_fill":"#A0A0A0"}}`},
}

@(private = "file")
Ink_Shot :: struct {
	quads: []Quad, // the last frame's
	w, h:  int,
	full:  []u8,
	bare:  []u8,
	bg:    [4]f32,
}

@(private = "file")
g_ink: Ink_Shot

@(private = "file")
ink_render :: proc(quads: []Quad, out: []u8, png: cstring = nil) -> bool {
	buf: [^]Quad
	cap, pw, ph: i32
	slot := diri_os_headless_quad_acquire(&buf, &cap)
	if slot < 0 do return false
	copy(buf[:cap], quads)
	hd := diri_os_headless_submit_async(slot, i32(len(quads)), INK_W, INK_H, &g_ink.bg[0])
	if hd == nil || !diri_os_headless_async_finish(hd, raw_data(out), i32(len(out)), &pw, &ph, png) do return false
	g_ink.w, g_ink.h = int(pw), int(ph)
	return true
}

// The frame on screen, taken for ink_measure.
@(private = "file")
ink_take :: proc(name: string) -> bool {
	delete(g_ink.quads)
	g_ink.quads = make([]Quad, g_sc.qc)
	copy(g_ink.quads, g_sc.quads[:g_sc.qc])
	g_ink.bg = g_sc.bg
	if g_ink.bg[3] < 0.99 { // glass: the window is over a light sidebar material
		g_ink.bg = color_over(g_ink.bg, Color{0.89, 0.91, 0.93, 1})
	}
	png: cstring
	if len(g_sc.png) > 0 && len(name) > 0 do png = fmt.ctprintf("%s/%s.png", g_sc.png, name)
	return ink_render(g_ink.quads, g_ink.full, png)
}

@(private = "file")
ink_frame :: proc(n := 1, events: ..Event) {
	for i in 0 ..< n {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		ev := i == 0 ? events : nil
		_ = app_frame(raw_data(ev), i32(len(ev)), INK_W, INK_H, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
}

@(private = "file")
ink_geom :: proc() -> Sidebar_Geom {
	lay := compute_shell_layout(INK_W, INK_H, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, INK_H, lay.sidebar_clip_r)
}

@(private = "file")
ink_px :: proc(img: []u8, x, y: int) -> Color {
	i := (clamp(y, 0, g_ink.h - 1) * g_ink.w + clamp(x, 0, g_ink.w - 1)) * 4
	return Color{f32(img[i + 2]) / 255, f32(img[i + 1]) / 255, f32(img[i]) / 255, 1}
}

@(private = "file")
ink_dist :: proc(a, b: Color) -> f32 {
	return max(abs(a[0] - b[0]), abs(a[1] - b[1]), abs(a[2] - b[2]))
}

// What is drawn inside `box`: how its solid part stands out from what is under it, 0 = nothing there.
@(private = "file")
ink_measure :: proc(box: Rect) -> f32 {
	rest := make([dynamic]Quad, 0, len(g_ink.quads), context.temp_allocator)
	for q in g_ink.quads do if !(q.x >= box.x && q.y >= box.y && q.x + q.w <= box.x + box.w && q.y + q.h <= box.y + box.h) do append(&rest, q)
	if len(rest) == len(g_ink.quads) || !ink_render(rest[:], g_ink.bare) do return 0
	got := make([dynamic]f32, 0, 4096, context.temp_allocator)
	for y in int(box.y * 2) ..< int((box.y + box.h) * 2) {
		for x in int(box.x * 2) ..< int((box.x + box.w) * 2) {
			a, b := ink_px(g_ink.full, x, y), ink_px(g_ink.bare, x, y)
			if ink_dist(a, b) > 0.02 do append(&got, contrast_ratio(a, b))
		}
	}
	if len(got) < 8 do return 0
	slice.sort(got[:])
	n := max(4, len(got) / 10) // the rest is soft edges, and the unlit dots of a mark made of them
	sum: f32
	for v in got[len(got) - n:] do sum += v
	return sum / f32(n)
}

@(private = "file")
ink_put :: proc(only := "") {
	now := diri_now_unix()
	for &w in INK_ROWS {
		i := find_agent_idx_by_id(&g_app, w.id)
		a := &g_app.agents[i]
		if w.term do a.data = Terminal_Data{agent = .Claude}
		a.turn = w.status == .Working ? .Working : w.status == .Connecting ? .Connecting : .Idle
		a.needs_attention = w.status == .Pending_Approval || w.status == .Awaiting_Input
		a.unread = w.status == .Completed ? .Reply : .No
		a.left_on = w.status == .Left_On
		a.status_failed_at = w.status == .Failed ? now : 0
		a.last_viewed_at = now - 100
	}
}

@(private = "file")
ink_row_rect :: proc(id: string) -> Rect {
	sg := ink_geom()
	r, _ := sidebar_find_agent_rect(&sg, find_agent_idx_by_id(&g_app, id))
	return r
}

@(private = "file")
ink_logo_box :: proc(r: Rect, w: ^Ink_Row) -> Rect {return Rect{r.x + (len(w.parent) > 0 ? 45 : 6), r.y + r.h * 0.5 - 10, 20, 20}}
@(private = "file")
ink_title_box :: proc(r: Rect, w: ^Ink_Row) -> Rect {
	x: f32 = len(w.parent) > 0 ? 64 : 28
	return Rect{r.x + x, r.y, r.w - 62 - x, r.h}
}
@(private = "file")
ink_mark_box :: proc(r: Rect, wide := false) -> Rect {
	w: f32 = wide ? 54 : 20
	return Rect{r.x + r.w - 4 - w, r.y + r.h * 0.5 - 10, w, 20}
}

@(private = "file")
ink_begin :: proc(t: ^testing.T, name: string) -> (home: string, ok: bool) {
	home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":false,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s"}}],"threads":[`, home)
	now := diri_now_unix()
	for w, i in INK_ROWS do fmt.sbprintf(&b, `%s{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"%s","parent_id":"%s","running":false,"updated_at":%d,"messages":[]}}`, i > 0 ? "," : "", w.id, w.title, home, w.model, w.parent, now - i64(i) * 60)
	for i in 0 ..< 2 do fmt.sbprintf(&b, `,{{"id":"i-old%d","group_idx":0,"title":"Put away","cwd":"%s","model_id":"claude-opus-5-5","running":false,"updated_at":%d,"messages":[]}}`, i, home, now - 90000)
	strings.write_string(&b, "]}")
	if !sc_load(t, home, strings.to_string(b), "i-codex") do return
	for i in 0 ..< 2 do _ = ui_view_put(&g_app.ui_view, i == 0 ? "i-old0" : "i-old1", Ui_Thread_View{settled_at = now - 60, last_viewed_at = now - 100})
	g_prt_last_tick = 1e18 // the records are the test's: nothing is loaded, read or saved
	g_prt_count = 0
	for w in INK_ROWS {
		if w.linked {
			th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, w.id)]
			th.pr.number, th.pr.state, th.pr.checks = 412, w.pr, w.checks
		} else if w.pr != .Unknown {
			r := &g_prt[g_prt_count]
			g_prt_count += 1
			r^ = {pr_count = 1}
			ws_set(r.id_buf[:], &r.id_len, w.id)
			r.prs[0] = {number = 412, state = w.pr}
			g_prt_gen += 1
		}
	}
	g_app.sbg.show_all[0] = true
	g_ink.full = make([]u8, int(INK_W * INK_H) * 16)
	g_ink.bare = make([]u8, len(g_ink.full))
	return home, true
}

@(private = "file")
ink_end :: proc(home: string, skin: Skin_Id) {
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	g_app.sbg = {}
	g_app.sidebar_scroll = {}
	g_app.skin, g_app.skin_plugin_slot, g_app.skin_plugin_len = skin, 0, 0
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	skin_plugins_clear()
	themes_bump()
	g_prt_count, g_prt_last_tick = 0, -10
	g_prt_gen += 1
	delete(g_ink.quads)
	delete(g_ink.full)
	delete(g_ink.bare)
	g_ink = {}
	wl_remove_tree(home)
	delete(home)
}

@(test)
test_sidebar_marks_stand_out_in_every_skin :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png {delete(png); g_sc.png = ""}
	g_marks_still, g_marks_still_fixed = true, true
	defer g_marks_still, g_marks_still_fixed = false, false
	was := g_app.skin
	home, ok := ink_begin(t, "sidebar-ink")
	defer ink_end(home, was)
	if !ok do return

	Skin :: struct {id: Skin_Id, slot: u16, name: string}
	skins := make([dynamic]Skin) // a frame empties the temp allocator
	defer delete(skins)
	names := make([dynamic]string)
	defer {
		for n in names do delete(n)
		delete(names)
	}
	for id in SKIN_BUILTIN_ORDER {
		append(&names, fmt.aprintf("%v", id))
		append(&skins, Skin{id, 0, names[len(names) - 1]})
	}
	for p in INK_PLUGINS {
		slot, pok, why := skin_plugin_register_mem(p[0], p[0], transmute([]u8)p[1])
		if testing.expect(t, pok, why) do append(&skins, Skin{.Plugin, slot, p[0]})
	}

	// The states next to each other: their marks differ in more than place, and what lights the row is as wide
	// and as square as the skin's highlight.
	State_Mark :: struct {what: string, px: [40 * 40]Color}
	seen := make([dynamic]State_Mark)
	defer delete(seen)
	note :: proc(t: ^testing.T, seen: ^[dynamic]State_Mark, skin, row: string, w: ^Ink_Row, box: Rect) {
		if w.linked || w.status == .Connecting || w.id == "i-input" || w.id == "i-kid" || skin == "Default" do return // asks as an approval does; starts as work does
		m := State_Mark{what = w.title}
		for y in 0 ..< 40 do for x in 0 ..< 40 {
			a, b := ink_px(g_ink.full, int(box.x * 2) + x, int(box.y * 2) + y), ink_px(g_ink.bare, int(box.x * 2) + x, int(box.y * 2) + y)
			m.px[y * 40 + x] = a - b
		}
		for &o in seen {
			apart, most: f32
			for i in 0 ..< len(m.px) {
				apart += ink_dist(m.px[i], o.px[i])
				most += max(ink_dist(m.px[i], {}), ink_dist(o.px[i], {}))
			}
			testing.expectf(t, apart > most * 0.4, "%s, %s: %s and %s look alike (%.2f)", skin, row, m.what, o.what, apart / most)
		}
		append(seen, m)
	}
	patch :: proc(x, y: f32) -> (c: Color) {
		for j in 0 ..< 4 do for i in 0 ..< 8 do c += ink_px(g_ink.full, int(x * 2) + i, int(y * 2) + j) / 32
		return
	}
	lit :: proc(t: ^testing.T, skin: string, square: bool) {
		idle := ink_row_rect("i-claude")
		bands: [3]Color
		for id, i in ([3]string{"i-done", "i-appr", "i-error"}) {
			r := ink_row_rect(id)
			bands[i] = patch(r.x + r.w * 0.62, r.y + r.h * 0.5)
			off := ink_dist(bands[i], patch(idle.x + idle.w * 0.62, idle.y + idle.h * 0.5))
			testing.expectf(t, off > 0.05, "%s: %s lights its row by %.3f", skin, id, off)
			if !square do continue
			for x in ([2]f32{r.x + 3, r.x + r.w - 7}) {
				corner := patch(x, r.y + 3)
				testing.expectf(t, ink_dist(corner, bands[i]) < 0.09, "%s: the light of %s does not reach its corner", skin, id)
			}
		}
		for i in 0 ..< 3 do testing.expectf(t, ink_dist(bands[i], bands[(i + 1) % 3]) > 0.05, "%s: lit rows %d and %d look alike", skin, i, (i + 1) % 3)
	}

	check :: proc(t: ^testing.T, skin, row, what: string, box: Rect) {
		c := ink_measure(box)
		if skin != "Default" do testing.expectf(t, c >= INK_MIN - INK_ROUNDING, "%s, %s: %s stands out %.2f to 1", skin, row, what, c)
	}
	for s in skins {
		g_app.skin, g_app.skin_plugin_slot = s.id, s.slot
		g_app.skin_plugin_len = copy(g_app.skin_plugin_buf[:], s.name)
		themes_bump()
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "i-codex"))
		sbg_mark_dirty(&g_app, false)
		ink_frame(40, Event{kind = .Mouse_Move, x = 900, y = 400})
		ink_put()
		ink_frame(90)
		if !testing.expect(t, ink_take(fmt.tprintf("%s-rows", s.name)), "rendered") do return
		if s.name != "Default" do lit(t, s.name, skin_row_radius(&Theme{skin = s.id, skin_plugin_slot = s.slot}, 99) <= 3)
		clear(&seen)
		for &w in INK_ROWS {
			r := ink_row_rect(w.id)
			row := w.id == "i-codex" ? "selected" : "row"
			check(t, s.name, row, fmt.tprintf("%s logo", w.title), ink_logo_box(r, &w))
			if w.status != .Idle || w.pr != .Unknown {
				check(t, s.name, row, fmt.tprintf("%s mark", w.title), ink_mark_box(r, w.linked))
				note(t, &seen, s.name, row, &w, ink_mark_box(r))
			}
			check(t, s.name, row, fmt.tprintf("%s title", w.title), ink_title_box(r, &w))
		}
		sg := ink_geom()
		check(t, s.name, "row", "Closed", sg.sbg.closed_r)
		// Picked together with others: the open row and one beside it.
		for id in ([2]string{"i-gemini", "i-codex"}) do sbsel_set_id(&g_app, id, true)
		ink_put()
		ink_frame(24)
		if !testing.expect(t, ink_take(""), "rendered") do return
		for &w in INK_ROWS do if w.id == "i-gemini" || w.id == "i-codex" {
			r := ink_row_rect(w.id)
			check(t, s.name, "picked", fmt.tprintf("%s logo", w.title), ink_logo_box(r, &w))
			check(t, s.name, "picked", fmt.tprintf("%s title", w.title), ink_title_box(r, &w))
		}
		sbsel_clear(&g_app)
		ink_put()
		ink_frame(24)
		for hovered in ([2]bool{true, false}) {
			sheet: []u8
			if len(g_sc.png) > 0 {
				sheet = make([]u8, len(g_ink.full))
				copy(sheet, g_ink.full)
			}
			clear(&seen)
			for &w in INK_ROWS {
				if hovered {
					r := ink_row_rect(w.id)
					ink_frame(24, Event{kind = .Mouse_Move, x = r.x + 70, y = r.y + r.h * 0.5})
				} else {
					select_agent(&g_app, find_agent_idx_by_id(&g_app, w.id))
					ink_frame(24, Event{kind = .Mouse_Move, x = 900, y = 400})
					ink_put() // opening it is what clears its state
					ink_frame(8)
				}
				if !testing.expect(t, ink_take(""), "rendered") do return
				r := ink_row_rect(w.id)
				row := hovered ? "hovered" : "selected"
				check(t, s.name, row, fmt.tprintf("%s logo", w.title), ink_logo_box(r, &w))
				check(t, s.name, row, fmt.tprintf("%s title", w.title), ink_title_box(r, &w))
				if hovered do check(t, s.name, row, fmt.tprintf("%s close", w.title), Rect{r.x + r.w - 30, r.y + r.h * 0.5 - 10, 20, 20})
				else if w.status != .Idle || w.pr != .Unknown {
					check(t, s.name, row, fmt.tprintf("%s mark", w.title), ink_mark_box(r, w.linked))
					note(t, &seen, s.name, row, &w, ink_mark_box(r))
				}
				if len(sheet) > 0 {
					a, b := int(r.y * 2 - 2) * g_ink.w * 4, int((r.y + r.h) * 2 + 2) * g_ink.w * 4
					copy(sheet[a:b], g_ink.full[a:b])
				}
			}
			if len(sheet) > 0 {
				_ = os.write_entire_file(fmt.tprintf("%s/%s-%s.bgra", g_sc.png, s.name, hovered ? "hover" : "sel"), sheet[:g_ink.w * g_ink.h * 4])
				delete(sheet)
			}
			ink_frame(24, Event{kind = .Mouse_Move, x = 900, y = 400})
		}
		free_all(context.temp_allocator)
	}
}
