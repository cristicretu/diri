package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

// Dragging rows onto Settled and back out of it (sidebar_drop_settle.odin) through the real app_frame
// (headless Metal), on the made-up sessions of sidebar_close_tests.odin. DIRI_SIDEBAR_PNG=<dir> also
// writes the frames, in both themes.

// Drags session `id` to (tx, ty), takes the picture `drop-<theme>-<shot>` there, then lets go.
@(private = "file")
sd_drag_to :: proc(id: string, tx, ty: f32, theme := "", shot := "", after := 60) {
	x, y := sc_at(id)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	for k in 1 ..= 16 do sc_frame(Event{kind = .Mouse_Move, x = x + (tx - x) * f32(k) / 16, y = y + (ty - y) * f32(k) / 16})
	sc_settle(20)
	sc_frame(Event{kind = .Mouse_Move, x = tx, y = ty}) // a frame is drawn for the picture
	if len(shot) > 0 do sc_shot(fmt.tprintf("drop-%s-%s", theme, shot)) // named after the frames: they free the temp allocator
	sc_frame(Event{kind = .Mouse_Up, x = tx, y = ty})
	sc_settle(after)
}

@(private = "file")
sd_mid :: proc(r: Rect) -> (f32, f32) {return r.x + r.w * 0.5, r.y + r.h * 0.5}

@(test)
test_sidebar_drop_settle_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-drop-settle-%d", #directory, os.get_pid())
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
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbd = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	for dark in ([2]bool{true, false}) {
		if !sc_reset(t, home) do return
		g_app.dark_mode = dark
		theme := dark ? "dark" : "light"
		// Everything in the second project (g, h) is settled: its folder is not shown.
		g, h := find_agent_idx_by_id(&g_app, "s-g"), find_agent_idx_by_id(&g_app, "s-h")
		sbg_settle(&g_app, g)
		sbg_settle(&g_app, h)
		sc_settle()
		sg := sc_geom()
		testing.expect(t, !sg.sbg.folder_vis[1], "a project with nothing active is not shown")

		// 1. c dropped on Closed closes.
		c := find_agent_idx_by_id(&g_app, "s-c")
		sx, sy := sd_mid(sg.sbg.closed_r)
		sync.mutex_lock(&g_ad_test_mu) // g_ad is app-wide
		g_ad_motion = true
		sd_drag_to("s-c", sx, sy, theme, "01-over-settled", after = 2)
		testing.expect(t, sbg_settled_now(&g_app, c), "dropped on Settled: settled")
		when ODIN_OS == .Darwin do testing.expect(t, ad_dissolving(c), "it crumbles as a settle does")
		testing.expect(t, g_app.sb_drag.phase == nil, "the drag is over")
		sc_settle(90)
		g_ad_motion = false
		sync.mutex_unlock(&g_ad_test_mu)
		testing.expect(t, !ad_dissolving(c), "and is gone")
		sc_shot(fmt.tprintf("drop-%s-02-settled", theme))

		// 2. With Closed open, g dropped on the list goes back to its project, which shows again.
		g_app.sbg.closed_open = true
		sbg_mark_dirty(&g_app, false)
		sc_settle()
		sg = sc_geom()
		zx, zy := sd_mid(sbd_zone(&sg))
		testing.expect(t, sbd_zone(&sg).h > 0, "there is a list to drop on")
		sd_drag_to("s-g", zx, zy, theme, "03-over-list")
		testing.expect(t, !sbg_settled_now(&g_app, g), "dropped on the list: un-settled")
		sg = sc_geom()
		testing.expect(t, sg.sbg.folder_vis[1], "its project shows again")
		r, listed := sidebar_find_agent_rect(&sg, g)
		testing.expect(t, listed && r.y > sg.group_hdr_r[1].y && r.y < sg.group_end_y[1], "listed in its project")
		sc_shot(fmt.tprintf("drop-%s-04-back", theme))

		// 3. h let go back on its own shelf, or outside the sidebar: still settled.
		sg = sc_geom()
		sx, sy = sd_mid(sg.sbg.closed_r)
		sd_drag_to("s-h", sx, sy - 4)
		testing.expect(t, sbg_settled_now(&g_app, h), "dropped on its shelf: still settled")
		sd_drag_to("s-h", 700, 300)
		testing.expect(t, !sbg_settled_now(&g_app, h), "dropped on the workspace: open again, beside the open session")
		sbc_close_one(&g_app, h)
		sc_settle()
		testing.expect(t, g_app.sbd.zone_sp.value < 0.01 && g_app.sbd.glow_sp.value < 0.01, "nothing left lit")

		// 4. Unsettling into a collapsed project folder keeps the release spring in the list
		//    instead of aiming back down at the row's old slot in Settled.
		g_app.groups[0].collapsed = true
		sbg_mark_dirty(&g_app, false)
		sc_settle()
		sg = sc_geom()
		zx, zy = sd_mid(sbd_zone(&sg))
		sd_drag_to("s-c", zx, zy, after = 0)
		testing.expect(t, !sbg_settled_now(&g_app, c), "dropped on list with collapsed folder: un-settled")
		settle, settling := g_app.sb_drag.phase.(Sidebar_Drag_Settling)
		testing.expect(t, settling && settle.y_sp.target < sg.sbg.closed_r.y, "release spring does not aim back into Settled")
		sc_settle()
	}
}
