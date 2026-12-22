package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

// Settings › General › Prevent sleep while running, through the real app_frame: off at first, one
// click turns it on and the next off. DIRI_KEEP_AWAKE_PNG=<dir> writes it in dark and light, and
// with its tooltip open.
@(test)
test_keep_awake_row_in_general :: proc(t: ^testing.T) {
	when !HAS_KEEP_AWAKE do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/keep-awake-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_KEEP_AWAKE_PNG", context.allocator)
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	defer {
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
		g_app.keep_awake = false
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) {for _ in 0 ..< 40 do _ = frame(f)}
	shot :: proc(f: ^F, dir, name: string) {
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", dir, name), f.qc, f.w, f.h, &bg[0])
	}
	click :: proc(f: ^F, r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_app.settings_tab = .General
	g_app.settings_scroll.offset = 0
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	settle(&f)

	sg := compute_settings_geom(&g_app, f.w, f.h)
	row := -1
	for i in 0 ..< sg.row_count do if sg.row_kinds[i] == .Keep_Awake do row = i
	if !testing.expect(t, row >= 0, "a row on General") do return
	testing.expect_value(t, sg.row_kinds[row - 1], Settings_Select_Kind.Auto_Resume_Turns)
	testing.expect(t, settings_kind_is_switch(.Keep_Awake))
	testing.expect(t, !settings_switch_is_on(&g_app, .Keep_Awake), "off by default")
	title, tip_s := settings_row_label(&g_app, .Keep_Awake)
	testing.expect_value(t, title, "Prevent sleep while running")
	testing.expect(t, len(tip_s) > 0)
	if has_png do shot(&f, png, "dark-off")

	click(&f, sg.row_sel_r[row])
	settle(&f)
	testing.expect(t, g_app.keep_awake && settings_switch_is_on(&g_app, .Keep_Awake), "one click turns it on")
	testing.expect(t, app_build_prefs_snapshot(&g_app).keep_awake, "and it goes to the daemon")
	if has_png do shot(&f, png, "dark-on")

	g_app.dark_mode = false
	_ = frame(&f, Event{kind = .Mouse_Move, x = 1, y = 1})
	settle(&f)
	if has_png do shot(&f, png, "light-on")

	// The tooltip on the label, the row's only explanation.
	sg = compute_settings_geom(&g_app, f.w, f.h)
	lx, ly := sg.pane_r.x + 60, sg.row_y[row] + 17
	_ = frame(&f, Event{kind = .Mouse_Move, x = lx, y = ly})
	settle(&f)
	if has_png do time.sleep(600 * time.Millisecond) // the tooltip waits for a still pointer
	settle(&f)
	if has_png do shot(&f, png, "light-tip")
	g_app.dark_mode = true
	_ = frame(&f, Event{kind = .Mouse_Move, x = lx + 1, y = ly})
	settle(&f)
	if has_png do shot(&f, png, "dark-tip")

	click(&f, sg.row_sel_r[row])
	settle(&f)
	testing.expect(t, !g_app.keep_awake, "the next click turns it off")
}
