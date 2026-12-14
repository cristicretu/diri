package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

// The usage button at the bottom of the sidebar toggles its popover, through the real app_frame
// (headless Metal) on the made-up sessions of sidebar_close_tests.odin. DIRI_SIDEBAR_PNG=<dir> also
// writes the frames.

@(private = "file")
up_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(10)
}

@(private = "file")
up_open :: proc() -> bool {return behavior_is_open(&g_app.beh, ID_USAGE_POPOVER)}

@(test)
test_usage_button_toggles_popover :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/usage-popover-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		for behavior_is_open(&g_app.beh, ID_USAGE_POPOVER) do behavior_dismiss_top(&g_app.beh)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	sg := sc_geom()
	if !testing.expect(t, sg.usage_r.w > 0, "the usage button is shown") do return
	bx, by := sg.usage_r.x + sg.usage_r.w * 0.5, sg.usage_r.y + sg.usage_r.h * 0.5

	up_click(bx, by)
	testing.expect(t, up_open(), "a click on the button opens the popover")
	sc_shot("usage-01-open")
	up_click(bx, by)
	testing.expect(t, !up_open(), "a second click on the button closes it")
	sc_settle(10)
	testing.expect(t, !up_open(), "and it stays closed")
	sc_shot("usage-02-second-click")

	up_click(bx, by)
	testing.expect(t, up_open(), "a third click opens it again")
	up_click(700, 300)
	testing.expect(t, !up_open(), "a click outside closes it")

	up_click(bx, by)
	testing.expect(t, up_open(), "opens again")
	sc_key(.Escape)
	testing.expect(t, !up_open(), "Escape closes it")
}
