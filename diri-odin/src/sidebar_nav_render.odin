package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Opt-in visual capture: DIRI_SIDEBAR_NAV_PNG=<dir> renders the real Metal app frame for every
// platform chrome (macOS, Windows, Linux right-buttons, Linux left-buttons) and sidebar position
// (Left, Right, Hidden, narrow/wide Windows Right, Canvas open, light & dark).
// Nothing renders without the environment variable.

@(private = "file") SN_W :: f32(1240)
@(private = "file") SN_H :: f32(680)

@(private = "file")
g_sn: struct {
	quads:    [^]Quad,
	qcap, qc: i32,
	bg:       [4]f32,
}

@(private = "file")
sn_fixture :: proc() {
	wi := &g_app.ws_inspect
	wi.is_git_repo = true
	b := "odin/sidebar-nav-canvas"
	copy(wi.branch_buf[:], b)
	wi.branch_len = len(b)
	wi.additions, wi.deletions = 64, 187
	wi.has_pr, wi.pr_number = true, 1286
}

@(private = "file")
sn_frame :: proc(events: []Event = nil) {
	dark: bool
	ime: [4]f32
	sn_fixture()
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), SN_W, SN_H, 1.0 / 60, g_sn.quads, g_sn.qcap, &g_sn.qc, &g_sn.bg, &dark, &ime)
	if g_chrome.kind == .Mac { // headless renders have no system buttons: draw where AppKit puts them
		dl := Draw_List{quads = g_sn.quads, count = g_sn.qc, cap = g_sn.qcap}
		cy := toolbar_row_center_y()
		cols := [3]u32{0xFF5F57, 0xFEBC2E, 0x28C840}
		for i in 0 ..< 3 do draw_rect(&dl, Rect{16 + f32(i) * 20 + 1, cy - 6, 12, 12}, rgba_hex(cols[i]), 6)
		g_sn.qc = dl.count
	}
}

@(private = "file")
sn_png :: proc(t: ^testing.T, out, name: string) {
	p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", out, name), context.temp_allocator)
	bg := g_sn.bg
	bg[3] = 1
	testing.expect(t, diri_os_headless_render_png(p, g_sn.qc, SN_W, SN_H, &bg[0]))
}

@(private = "file")
sn_thread :: proc(b: ^strings.Builder, id, title, cwd: string, grp: int, age_sec: i64, first: bool) {
	if !first do strings.write_byte(b, ',')
	fmt.sbprintf(b, `{{"id":"%s","group_idx":%d,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, grp, title, cwd, diri_now_unix() - age_sec)
	strings.write_string(b, `{"from_user":true,"model_id":"claude-opus-5-5","text":"Add back/forward visit history and a Canvas button to the sidebar top bar, and check every platform and sidebar position.","steps":[]},`)
	strings.write_string(b, `{"from_user":false,"model_id":"claude-opus-5-5","text":"- **Visit history:** Back and Forward step through visited sessions without duplicating consecutive entries and skip closed threads.\n- **Canvas toggle:** Opens the spatial Canvas plane from the sidebar header and lands smoothly back on click.\n- **Cross-platform fit:** Adapts cleanly to macOS traffic lights, Windows 138 px caption buttons, and Linux left/right captions at every sidebar width.","steps":[]}`)
	strings.write_string(b, "]}")
}

@(test)
test_sidebar_nav_render :: proc(t: ^testing.T) {
	out, ok := os.lookup_env("DIRI_SIDEBAR_NAV_PNG", context.allocator)
	if !ok do return
	defer delete(out)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-nav-render-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	saved_chrome := g_chrome
	defer {
		canvas_close()
		g_chrome = saved_chrome
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
	}

	_ = os.make_directory_all(out)
	repo_a := "/tmp/diri-nav-dirijor"
	repo_b := "/tmp/diri-nav-anara"
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":false,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-a"}},"groups":[{{"name":"dirijor","path":"%s"}},{{"name":"anara-web","path":"%s"}}],"threads":[`, repo_a, repo_b)
	sn_thread(&b, "t-a", "Sidebar top bar polish", repo_a, 0, 120, true)
	sn_thread(&b, "t-b", "120 Hz Metal soft mask", repo_a, 0, 840, false)
	sn_thread(&b, "t-c", "Clean browser captures", repo_a, 0, 3600, false)
	sn_thread(&b, "t-d", "Refresh token rotation", repo_b, 1, 7200, false)
	strings.write_string(&b, "]}")

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/state.json", dir)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return
	g_sn.quads = diri_os_headless_quad_buf(&g_sn.qcap)

	// Build a realistic 3-step history and step back once so BOTH Back and Forward are enabled,
	// demonstrating active/enabled chevrons clearly (then also capture disabled-forward state).
	sidebar_nav_reset(&g_app.nav_hist)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-c"))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-b"))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-a"))
	testing.expect(t, sidebar_nav_go_back(&g_app)) // now on t-b: Back -> t-c, Forward -> t-a
	testing.expect(t, sidebar_nav_go_forward(&g_app)) // back on t-a: Back -> t-b (enabled), Forward -> disabled
	testing.expect(t, sidebar_nav_go_back(&g_app)) // on t-b: both Back & Forward enabled

	set_view :: proc(kind: Chrome_Style, left_caps: bool, side: Sidebar_Side, open: bool, sb_w: f32, dark: bool) {
		canvas_close()
		g_chrome = chrome_default(kind)
		g_chrome.left = left_caps
		g_app.dark_mode = dark
		g_app.theme_preset = .Neutral
		g_app.ui_zoom = 1.0
		g_app.sidebar_side = side
		g_app.sidebar_open = open
		g_app.sidebar_width = sb_w
		g_app.sidebar_open_sp = spring_init(open ? 1.0 : 0.0)
		g_app.sidebar_side_sp = spring_init(side == .Right ? 1.0 : 0.0)
		g_app.mouse_x, g_app.mouse_y = -100, -100
		for _ in 0 ..< 4 do sn_frame()
	}

	// 1. macOS — Right & Left (Light + Dark) + Hidden
	set_view(.Mac, true, .Right, true, 244, false); sn_png(t, out, "mac-right-light")
	set_view(.Mac, true, .Right, true, 244, true);  sn_png(t, out, "mac-right-dark")
	set_view(.Mac, true, .Left,  true, 244, false); sn_png(t, out, "mac-left-light")
	set_view(.Mac, true, .Left,  true, 244, true);  sn_png(t, out, "mac-left-dark")
	set_view(.Mac, true, .Right, false, 244, false); sn_png(t, out, "mac-hidden-light")

	// 2. Windows — Left & Right (Light + Dark) + Wide Right (284px) + Min Narrow Right (192px)
	set_view(.Windows, false, .Left,  true, 244, false); sn_png(t, out, "win-left-light")
	set_view(.Windows, false, .Left,  true, 244, true);  sn_png(t, out, "win-left-dark")
	set_view(.Windows, false, .Right, true, 244, false); sn_png(t, out, "win-right-light")
	set_view(.Windows, false, .Right, true, 244, true);  sn_png(t, out, "win-right-dark")
	set_view(.Windows, false, .Right, true, 284, true);  sn_png(t, out, "win-right-wide-dark")
	set_view(.Windows, false, .Right, true, 192, true);  sn_png(t, out, "win-right-narrow-dark")

	// 3. Linux — Right captions (Left & Right sidebar) + Left captions (Ubuntu/GNOME style)
	set_view(.Linux, false, .Left,  true, 244, true); sn_png(t, out, "linux-left-dark")
	set_view(.Linux, false, .Right, true, 244, true); sn_png(t, out, "linux-right-dark")
	set_view(.Linux, true,  .Left,  true, 244, true); sn_png(t, out, "linux-leftcaps-left-dark")

	// 4. Click Canvas button through real app_frame event -> verify Canvas opens & button shows active state
	set_view(.Mac, true, .Right, true, 244, false)
	lay := compute_shell_layout(SN_W, SN_H, .Right, 244, 1.0, 1.0)
	cy := toolbar_row_center_y()
	tog := Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14.0, 28, 28}
	nr := sidebar_nav_layout(lay, tog, .Right, cy)
	cx, cy_btn := nr.canvas_r.x + nr.canvas_r.w * 0.5, nr.canvas_r.y + nr.canvas_r.h * 0.5
	evs := [2]Event{
		{kind = .Mouse_Down, x = cx, y = cy_btn},
		{kind = .Mouse_Up, x = cx, y = cy_btn},
	}
	sn_frame(evs[:])
	for _ in 0 ..< 45 do sn_frame()
	testing.expect(t, canvas_is_open(), "clicking Canvas header button opens Canvas")
	sn_png(t, out, "canvas-open-mac-right-light")

	// Click Canvas again to verify toggle closes smoothly back to the session
	sn_frame(evs[:])
	for _ in 0 ..< 45 do sn_frame()
	testing.expect(t, !canvas_is_open(), "clicking Canvas header button again closes Canvas")

	// Canvas open on Windows Left (dark)
	set_view(.Windows, false, .Left, true, 244, true)
	lay_w := compute_shell_layout(SN_W, SN_H, .Left, 244, 1.0, 0.0)
	cy_w := toolbar_row_center_y()
	tog_w := Rect{lay_w.sheet_r.x + lay_w.sheet_hdr_x, cy_w - 14.0, 28, 28}
	nr_w := sidebar_nav_layout(lay_w, tog_w, .Left, cy_w)
	evs_w := [2]Event{
		{kind = .Mouse_Down, x = nr_w.canvas_r.x + nr_w.canvas_r.w * 0.5, y = nr_w.canvas_r.y + nr_w.canvas_r.h * 0.5},
		{kind = .Mouse_Up, x = nr_w.canvas_r.x + nr_w.canvas_r.w * 0.5, y = nr_w.canvas_r.y + nr_w.canvas_r.h * 0.5},
	}
	sn_frame(evs_w[:])
	for _ in 0 ..< 45 do sn_frame()
	testing.expect(t, canvas_is_open(), "clicking Canvas header button on Windows Left opens Canvas")
	sn_png(t, out, "canvas-open-win-left-dark")

	// Hover + Tooltip capture on macOS Right (hovering Canvas button past TIP_DELAY)
	set_view(.Mac, true, .Right, true, 244, false)
	g_app.mouse_x, g_app.mouse_y = cx, cy_btn
	hover_ev := [1]Event{{kind = .Mouse_Move, x = cx, y = cy_btn}}
	sn_frame(hover_ev[:])
	g_tip.m.hover_since -= TIP_DELAY + 0.2
	for _ in 0 ..< 20 do sn_frame()
	sn_png(t, out, "hover-tooltip-mac-right-light")

	// Also capture state where Forward is disabled (at tip of visit history: Back enabled, Forward muted)
	testing.expect(t, sidebar_nav_go_forward(&g_app)) // back to t-a (tip of history)
	set_view(.Mac, true, .Right, true, 244, false)
	sn_png(t, out, "mac-right-light-tip")
}
