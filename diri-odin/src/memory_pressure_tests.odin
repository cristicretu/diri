package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The low-memory icon and its popover through the real app_frame (headless Metal), on the made-up
// sessions of sidebar_close_tests.odin. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
mp_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(20)
}

@(private = "file")
mp_away :: proc() {
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 300})
	sc_settle(20)
}

mp_fixture :: proc(level: Mem_Pressure_Level) {
	g_mem_pressure = {started = true, level = level, visible = true, row_count = 3}
	ids := [3]string{"s-a", "s-c", "s-e"}
	labels := [3]string{"Fix the login race", "Cache the font atlas", "Profile cold start"}
	logos := [3]Logo_Kind{.Claude, tui_agent_logo_id(.Codex), .Claude}
	mb := [3]u64{1434, 960, 640}
	for i in 0 ..< 3 {
		s := &g_mem_pressure.rows[i]
		ws_set(s.agent_id_buf[:], &s.agent_id_len, ids[i])
		ws_set(s.label_buf[:], &s.label_len, labels[i])
		s.logo, s.rss_bytes, s.can_move = logos[i], mb[i] * 1024 * 1024, true
		g_mem_pressure.total_bytes += s.rss_bytes
	}
	u := &g_app.usage_today
	u.scanned = true
	u.label_len = copy(u.label_buf[:], "$11.84 · 8.4M")
}

@(test)
test_memory_icon_in_the_sidebar_footer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/memory-icon-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	saved_mem := g_mem_pressure
	saved_usage := g_app.usage_today
	saved_hosts := g_remote.hosts
	g_remote.hosts = nil
	append(&g_remote.hosts, Remote_Host_Entry{name = strings.clone("forge")})
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		delete(g_remote.hosts[0].name)
		delete(g_remote.hosts)
		g_mem_pressure = saved_mem
		g_app.usage_today = saved_usage
		g_remote.hosts = saved_hosts
		g_app.locale = .EN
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
	is_open := proc() -> bool {return behavior_is_open(&g_app.beh, ID_MEM_POPOVER)}

	// Memory is fine: the footer is as it always was.
	g_mem_pressure = {}
	mp_away()
	calm := sc_geom()
	testing.expect_value(t, calm.mem_r, Rect{})

	// Low: one icon in the footer, and nothing opens by itself.
	mp_fixture(.Warning)
	mp_away()
	sg := sc_geom()
	testing.expect(t, sg.mem_r.w > 0 && sg.mem_r.w <= 28 && sg.mem_r.h <= 28, "one small icon")
	testing.expect(t, sg.mem_r.y >= sg.footer_r.y && sg.mem_r.x + sg.mem_r.w <= sg.settings_r.x, "in the footer, left of the gear")
	testing.expect(t, sg.usage_r.x + sg.usage_r.w <= sg.mem_r.x, "clear of the usage summary")
	testing.expect_value(t, sg.list_vp_r, calm.list_vp_r)
	testing.expect(t, g_app.beh.overlay_count == 0, "nothing opens by itself")
	sc_shot("mem-01-icon")

	// The icon opens and closes its list; a click outside and Escape close it too.
	mp_click(sg.mem_r)
	testing.expect(t, is_open(), "a click opens the list")
	sc_shot("mem-02-open")
	mp_click(sg.mem_r)
	testing.expect(t, !is_open(), "a second click closes it")
	mp_click(sg.mem_r)
	mp_click(Rect{700, 300, 2, 2})
	testing.expect(t, !is_open(), "a click outside closes it")
	mp_click(sg.mem_r)
	sc_key(.Escape)
	testing.expect(t, !is_open(), "Escape closes it")
	testing.expect(t, sc_geom().mem_r.w > 0, "and the icon stays")

	// Move hands over to the host picker.
	mp_click(sg.mem_r)
	mp_click(g_mem_pressure.row_hits[0].move_r)
	testing.expect(t, !is_open() && behavior_is_open(&g_app.beh, ID_CONTEXT_MENU), "Move opens the host picker")
	testing.expect_value(t, g_app.ctx_menu.target_kind, Ctx_Target_Kind.Move_Targets)
	sc_shot("mem-03-move")
	sc_key(.Escape)

	// Stop takes its row off the list, which stays open.
	mp_click(sg.mem_r)
	mp_click(g_mem_pressure.row_hits[2].stop_r)
	testing.expect(t, is_open(), "the list stays open after Stop")
	testing.expect_value(t, g_mem_pressure.row_count, 2)
	sc_shot("mem-04-stopped")

	// Hide takes the icon away; Critical brings it back.
	mp_click(g_mem_pressure.hide_r)
	testing.expect(t, !is_open() && sc_geom().mem_r.w == 0, "Hide takes the list and the icon away")
	testing.expect(t, mem_pressure_on_level(&g_mem_pressure, .Critical), "worse pressure samples again")
	mp_fixture(.Critical)
	mp_away()
	sc_shot("mem-05-critical")

	// Memory is fine again with the list open: both go.
	mp_click(sc_geom().mem_r)
	testing.expect(t, is_open(), "opens on Critical")
	_ = mem_pressure_on_level(&g_mem_pressure, .Normal)
	mp_away()
	testing.expect(t, !is_open() && sc_geom().mem_r.w == 0, "normal pressure closes the list")
	testing.expect_value(t, sc_geom().usage_r, calm.usage_r)

	// Beside "Update ready", in the narrowest sidebar and the longest language.
	saved_un, saved_w := g_un, g_app.sidebar_width
	defer {g_un = saved_un; g_app.sidebar_width = saved_w}
	mp_fixture(.Warning)
	g_app.locale = .ES
	g_app.sidebar_width = 192
	g_un = {phase = .Small, face = .Small, prev = .Small, vis = spring_init(1), grow = spring_init(0), mix = spring_init(1)}
	n := sc_geom()
	testing.expect(t, n.update_r.w > 0 && n.update_r.x + n.update_r.w <= n.mem_r.x, "Update ready sits left of the icon")
	testing.expect(t, n.usage_r.w >= 0, "the usage summary gives way")
	g_un = saved_un
	mp_away()
	mp_click(sc_geom().mem_r)
	testing.expect(t, is_open(), "opens in a narrow sidebar")
	sc_shot("mem-06-narrow-es")
	sc_key(.Escape)

	// Light, and the hidden sidebar.
	g_app.locale = .EN
	g_app.sidebar_width = saved_w
	g_app.dark_mode = false
	mp_away()
	mp_click(sc_geom().mem_r)
	sc_shot("mem-07-light")
	sc_key(.Escape)
	g_app.dark_mode = true
	g_app.sidebar_open = false
	g_app.sidebar_open_sp = spring_init(0)
	mp_away()
	for _ in 0 ..< 60 do sc_frame()
	sc_shot("mem-08-sidebar-hidden")
	testing.expect(t, g_app.beh.overlay_count == 0, "nothing opens over the session")
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
}
