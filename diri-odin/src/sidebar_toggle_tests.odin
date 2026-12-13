package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Tests for sidebar toggle button hit-testing and hover-to-peek geometry/state machine on both
// Left and Right sides across macOS, Windows and Linux chrome styles.
//
// Opt-in visual verification: DIRI_SIDEBAR_PEEK_PNG=<dir> renders Left/Right open & peek PNGs.

@(private = "file")
st_toggle_rect :: proc(w, h: f32, side: Sidebar_Side, open: bool) -> Rect {
	lay := compute_shell_layout(w, h, side, g_app.sidebar_width, open ? 1.0 : 0.0, -1.0)
	cy := toolbar_row_center_y()
	return Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
}

@(test)
test_peek_card_always_clears_sidebar_toggle :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_chrome, saved_zoom := g_chrome, g_app.ui_zoom
	defer g_chrome, g_app.ui_zoom = saved_chrome, saved_zoom

	W, H :: f32(1200), f32(760)
	Case :: struct {
		kind: Chrome_Style,
		left: bool,
	}
	for cs in ([?]Case{{.Mac, true}, {.Windows, false}, {.Linux, false}, {.Linux, true}}) {
		for z in ([5]f32{0.70, 0.85, 1.0, 1.25, 1.60}) {
			g_chrome = chrome_default(cs.kind)
			g_chrome.left = cs.left
			g_app.ui_zoom = z
			for side in Sidebar_Side {
				lay := compute_shell_layout(W, H, side, 244, 0.0, -1.0)
				cy := toolbar_row_center_y()
				tog := Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
				pk := compute_peek_card_rect(W, H, side, lay.sidebar_full_w, 1.0)
				testing.expectf(t, pk.y >= tog.y + tog.h + 4.0, "%v zoom %v %v: peek top %v must clear toggle bottom %v", cs, z, side, pk.y, tog.y + tog.h)
				grace := sidebar_peek_grace_rect(pk, tog)
				testing.expectf(t, rect_contains(grace, tog.x + tog.w * 0.5, tog.y + tog.h * 0.5), "%v zoom %v %v: grace %v must reach toggle %v", cs, z, side, grace, tog)
			}
		}
	}
}

@(test)
test_sidebar_peek_state_machine :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_chrome := g_chrome
	defer g_chrome = saved_chrome
	g_chrome = chrome_default(.Mac)

	W, H :: f32(1200), f32(760)
	for side in Sidebar_Side {
		app := new(App_State)
		defer free(app)
		app.sidebar_side = side
		app.sidebar_open = true
		app.sidebar_open_sp = spring_init(1.0)
		app.sidebar_width = 244.0
		app.elapsed_sec = 10.0

		lay := compute_shell_layout(W, H, side, app.sidebar_width, 0.0, -1.0)
		cy := toolbar_row_center_y()
		tog := Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
		pk := compute_peek_card_rect(W, H, side, lay.sidebar_full_w, 1.0)
		tx, ty := tog.x + tog.w * 0.5, tog.y + tog.h * 0.5

		// 1. Closing via toggle suppresses hover-peek while pointer remains on the toggle button.
		toggle_sidebar_open(app)
		testing.expect(t, !app.sidebar_open && app.sidebar_peek_suppress && !app.sidebar_peeking)
		app.sidebar_open_sp = spring_init(0.0) // close animation finished
		app.mouse_x, app.mouse_y = tx, ty
		sidebar_peek_update_pointer(app, tx, ty, W, pk, tog)
		app.elapsed_sec += 1.0
		sidebar_peek_tick(app, tog)
		testing.expectf(t, !app.sidebar_peeking, "%v: peek must stay suppressed after closing while pointer remains on toggle", side)

		// 2. Moving pointer away clears suppression.
		app.mouse_x, app.mouse_y = W * 0.5, H * 0.5
		sidebar_peek_update_pointer(app, W * 0.5, H * 0.5, W, pk, tog)
		testing.expectf(t, !app.sidebar_peek_suppress, "%v: leaving toggle clears suppression", side)

		// 3. Top edge corner above peek_r.y (outside toggle) does NOT trigger edge peek.
		corner_x := side == .Left ? f32(4.0) : W - 4.0
		sidebar_peek_update_pointer(app, corner_x, 8.0, W, pk, tog)
		testing.expectf(t, !app.sidebar_peeking, "%v: top corner above peek_r.y must not trigger edge peek", side)

		// 4. Hovering the toggle button starts a dwell (does not immediately pop open peek on click).
		app.mouse_x, app.mouse_y = tx, ty
		sidebar_peek_update_pointer(app, tx, ty, W, pk, tog)
		sidebar_peek_tick(app, tog)
		testing.expectf(t, !app.sidebar_peeking, "%v: entering toggle must wait dwell before peeking", side)

		// 5. Lingering past SIDEBAR_TOGGLE_PEEK_DELAY opens peek cleanly below the toggle.
		app.elapsed_sec += SIDEBAR_TOGGLE_PEEK_DELAY + 0.02
		sidebar_peek_tick(app, tog)
		testing.expectf(t, app.sidebar_peeking, "%v: hovering toggle past dwell opens peek", side)

		// 6. Moving down from toggle into peek card keeps peek open via grace bridge.
		sidebar_peek_update_pointer(app, pk.x + pk.w * 0.5, pk.y + 40.0, W, pk, tog)
		testing.expectf(t, app.sidebar_peeking, "%v: moving into peek card keeps peek open", side)

		// 7. Clicking toggle while peeking pins sidebar open and dismisses peek immediately.
		toggle_sidebar_open(app)
		testing.expectf(t, app.sidebar_open && !app.sidebar_peeking && app.peek_sp.value == 0, "%v: clicking toggle pins sidebar and clears peek", side)

		// 8. Edge hover below peek_r.y opens peek immediately when closed and settled.
		toggle_sidebar_open(app)
		app.sidebar_open_sp = spring_init(0.0)
		sidebar_peek_update_pointer(app, W * 0.5, H * 0.5, W, pk, tog)
		edge_x := side == .Left ? f32(4.0) : W - 4.0
		sidebar_peek_update_pointer(app, edge_x, pk.y + 80.0, W, pk, tog)
		testing.expectf(t, app.sidebar_peeking, "%v: edge hover below toolbar opens peek immediately", side)
	}
}

@(test)
test_sidebar_toggle_click_both_sides_and_peek :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sb-toggle-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}

	saved_chrome := g_chrome
	defer {
		g_chrome = saved_chrome
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
	}

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	repo := "/tmp/diri-sb-toggle-fixture"
	now := diri_now_unix()
	state_json := fmt.tprintf(
		`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-1"}},"groups":[{{"name":"acme/app","path":"%s"}}],"threads":[{{"id":"s-1","group_idx":0,"title":"Sidebar toggle test","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Check toggle","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Ready.","steps":[]}}]}},{{"id":"s-2","group_idx":0,"title":"Second pane","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Pane two","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Done.","steps":[]}}]}}]}}`,
		repo, repo, now, repo, now - 60,
	)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)state_json) == nil) do return

	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return

	W, H :: f32(1200), f32(760)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	qc: i32
	bg: [4]f32
	dark: bool
	ime: [4]f32

	step :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32, evs: []Event = nil) {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(evs), i32(len(evs)), W, H, 1.0 / 60, quads, qcap, qc, bg, dark, ime)
	}
	click :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, dark: ^bool, ime: ^[4]f32, r: Rect) {
		cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
		evs := [3]Event{
			{kind = .Mouse_Move, x = cx, y = cy},
			{kind = .Mouse_Down, x = cx, y = cy},
			{kind = .Mouse_Up, x = cx, y = cy},
		}
		step(quads, qcap, qc, bg, dark, ime, evs[:])
	}

	for chrome_kind in ([3]Chrome_Style{.Mac, .Windows, .Linux}) {
		g_chrome = chrome_default(chrome_kind)
		for side in Sidebar_Side {
			g_app.sidebar_side = side
			g_app.sidebar_side_sp = spring_init(side == .Right ? 1.0 : 0.0)
			g_app.sidebar_open = true
			g_app.sidebar_open_sp = spring_init(1.0)
			g_app.sidebar_peeking = false
			g_app.peek_sp = spring_init(0.0)
			g_app.sidebar_peek_suppress = false
			g_app.splits = {}
			for _ in 0 ..< 5 do step(quads, qcap, &qc, &bg, &dark, &ime)

			// 1. Clicking toggle while OPEN closes the sidebar (was swallowed by titlebar drag on Left / non-Mac!).
			tog := st_toggle_rect(W, H, side, true)
			click(quads, qcap, &qc, &bg, &dark, &ime, tog)
			testing.expectf(t, !g_app.sidebar_open, "%v %v: clicking toggle when open must close sidebar", chrome_kind, side)
			testing.expectf(t, !g_app.sidebar_peeking, "%v %v: closing via toggle must not open peek", chrome_kind, side)

			// Settle closed and move pointer away.
			for _ in 0 ..< 30 do step(quads, qcap, &qc, &bg, &dark, &ime)
			away := [1]Event{{kind = .Mouse_Move, x = W * 0.5, y = H * 0.5}}
			step(quads, qcap, &qc, &bg, &dark, &ime, away[:])

			// 2. Clicking toggle while CLOSED opens the sidebar without opening ⌘K.
			tog_closed := st_toggle_rect(W, H, side, false)
			click(quads, qcap, &qc, &bg, &dark, &ime, tog_closed)
			testing.expectf(t, g_app.sidebar_open, "%v %v: clicking toggle when closed must open sidebar", chrome_kind, side)
			testing.expectf(t, g_app.beh.overlay_count == 0, "%v %v: clicking toggle must not open command palette", chrome_kind, side)

			// 3. Clicking toggle while PEEKING pins the sidebar open (was hitting Search row on Right!).
			toggle_sidebar_open(&g_app)
			g_app.sidebar_open_sp = spring_init(0.0)
			g_app.sidebar_peek_suppress = false
			g_app.sidebar_peeking = true
			g_app.peek_sp = spring_init(1.0)
			step(quads, qcap, &qc, &bg, &dark, &ime)
			click(quads, qcap, &qc, &bg, &dark, &ime, tog_closed)
			testing.expectf(t, g_app.sidebar_open && !g_app.sidebar_peeking, "%v %v: clicking toggle while peeking must open sidebar", chrome_kind, side)
			testing.expectf(t, g_app.beh.overlay_count == 0, "%v %v: clicking toggle while peeking must not hit Search", chrome_kind, side)

			// 4. In a 2-pane split with sidebar closed and the OTHER pane focused, toggle still opens sidebar.
			layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"splits":[{"focused":1,"panes":[{"k":"chat","id":"s-1"},{"k":"chat","id":"s-2"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
			if side == .Right do g_app.splits[0].focused = 0 // make the pane under the right toggle unfocused
			g_app.sidebar_open = false
			g_app.sidebar_open_sp = spring_init(0.0)
			g_app.sidebar_peeking = false
			g_app.peek_sp = spring_init(0.0)
			for _ in 0 ..< 5 do step(quads, qcap, &qc, &bg, &dark, &ime)
			click(quads, qcap, &qc, &bg, &dark, &ime, tog_closed)
			testing.expectf(t, g_app.sidebar_open, "%v %v: clicking toggle over unfocused split pane must open sidebar", chrome_kind, side)
		}
	}

	// Optional visual verification PNGs (DIRI_SIDEBAR_PEEK_PNG=<dir>).
	if out, ok := os.lookup_env("DIRI_SIDEBAR_PEEK_PNG", context.allocator); ok {
		defer delete(out)
		_ = os.make_directory_all(out)
		g_chrome = chrome_default(.Mac)
		g_app.splits = {}
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-1"))

		save_png :: proc(t: ^testing.T, quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, out, name: string) {
			dl := Draw_List{quads = quads, count = qc^, cap = qcap}
			cy := toolbar_row_center_y()
			cols := [3]u32{0xFF5F57, 0xFEBC2E, 0x28C840}
			for i in 0 ..< 3 do draw_rect(&dl, Rect{16 + f32(i) * 20 + 1, cy - 6, 12, 12}, rgba_hex(cols[i]), 6)
			qc^ = dl.count
			p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", out, name), context.temp_allocator)
			b := bg^
			b[3] = 1
			testing.expect(t, diri_os_headless_render_png(p, qc^, W, H, &b[0]))
		}

		for side in Sidebar_Side {
			sname := side == .Left ? "left" : "right"
			g_app.sidebar_side = side
			g_app.sidebar_side_sp = spring_init(side == .Right ? 1.0 : 0.0)

			// Open + hover on toggle
			g_app.sidebar_open = true
			g_app.sidebar_open_sp = spring_init(1.0)
			g_app.sidebar_peeking = false
			g_app.peek_sp = spring_init(0.0)
			tog := st_toggle_rect(W, H, side, true)
			hov := [1]Event{{kind = .Mouse_Move, x = tog.x + 14, y = tog.y + 14}}
			for _ in 0 ..< 10 do step(quads, qcap, &qc, &bg, &dark, &ime, hov[:])
			save_png(t, quads, qcap, &qc, &bg, out, fmt.tprintf("mac-%s-open", sname))

			// Closed + peeking below toggle, hovering toggle
			g_app.sidebar_open = false
			g_app.sidebar_open_sp = spring_init(0.0)
			g_app.sidebar_peek_suppress = false
			g_app.sidebar_peeking = true
			g_app.peek_sp = spring_init(1.0)
			tog_c := st_toggle_rect(W, H, side, false)
			hov_c := [1]Event{{kind = .Mouse_Move, x = tog_c.x + 14, y = tog_c.y + 14}}
			for _ in 0 ..< 10 do step(quads, qcap, &qc, &bg, &dark, &ime, hov_c[:])
			save_png(t, quads, qcap, &qc, &bg, out, fmt.tprintf("mac-%s-peek", sname))
		}
	}
}
