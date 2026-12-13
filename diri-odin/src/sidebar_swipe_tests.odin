package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

// Trackpad swipes on sidebar rows (sidebar_swipe.odin): the pure decisions, then real swipes through
// app_frame on made-up sessions. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(test)
test_sb_swipe_decide :: proc(t: ^testing.T) {
	testing.expect_value(t, sb_swipe_decide(3, 1, true), Sb_Swipe_Mode.Deciding) // too little movement
	testing.expect_value(t, sb_swipe_decide(-12, 2, true), Sb_Swipe_Mode.Swiping)
	testing.expect_value(t, sb_swipe_decide(12, 2, false), Sb_Swipe_Mode.Scrolling) // not over a row
	testing.expect_value(t, sb_swipe_decide(10, 8, true), Sb_Swipe_Mode.Scrolling) // diagonal scrolls
	testing.expect_value(t, sb_swipe_decide(1, -20, true), Sb_Swipe_Mode.Scrolling)
}

@(test)
test_sb_swipe_visual_and_commit :: proc(t: ^testing.T) {
	// Toward an action the row follows 1:1; toward none it resists and stays short of the threshold.
	testing.expect_value(t, sb_swipe_visual(-60, true, false, 240), f32(-60))
	far := sb_swipe_visual(200, true, false, 240)
	testing.expect(t, far > 0 && far < sb_swipe_threshold(240), "no-op direction rubber-bands")
	testing.expect_value(t, sb_swipe_visual(400, true, true, 240), f32(240) + 160 * SB_SWIPE_RUBBER)
	// Threshold: 35% of a narrow row, 80 pt on a wide one.
	testing.expect_value(t, sb_swipe_threshold(200), f32(70))
	testing.expect_value(t, sb_swipe_threshold(400), f32(80))
	testing.expect_value(t, sb_swipe_commit(-81, 400, .Settle, .Mark_Unread), Sb_Swipe_Act.Settle)
	testing.expect_value(t, sb_swipe_commit(81, 400, .Settle, .Mark_Unread), Sb_Swipe_Act.Mark_Unread)
	testing.expect_value(t, sb_swipe_commit(-79, 400, .Settle, .Mark_Unread), Sb_Swipe_Act.None)
	testing.expect_value(t, sb_swipe_commit(90, 400, .Settle, .None), Sb_Swipe_Act.None)
}

@(private = "file")
sw_gesture :: proc(id: string, dx, dy: f32, steps := 10, shot := "", end := Scroll_Phase.Ended) {
	x, y := sc_at(id)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Scroll, x = x, y = y, key = Key_Code(1), phase = i32(Scroll_Phase.Began)})
	for _ in 0 ..< steps do sc_frame(Event{kind = .Scroll, x = x, y = y, dx = dx / f32(steps), dy = dy / f32(steps), key = Key_Code(1), phase = i32(Scroll_Phase.Changed)})
	if len(shot) > 0 do sc_shot(shot)
	sc_frame(Event{kind = .Scroll, x = x, y = y, key = Key_Code(1), phase = i32(end)})
	sc_frame(Event{kind = .Scroll, x = x, y = y, dx = dx * 0.1, dy = dy * 0.1, key = Key_Code(1), phase = i32(Scroll_Phase.Momentum)})
	sc_settle(40)
}

@(test)
test_sidebar_swipe_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/sidebar-swipe-%d", #directory, os.get_pid())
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
		g_app.sb_swipe = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	// 1. Left past the threshold settles; short of it springs back.
	if !sc_reset(t, home) do return
	sc_shot("swipe-00-rest")
	c := find_agent_idx_by_id(&g_app, "s-c")
	sw_gesture("s-c", -40, 2)
	testing.expect(t, !sbg_settled_now(&g_app, c), "a short swipe does nothing")
	testing.expect_value(t, sb_swipe_offset(&g_app, c), f32(0))
	sw_gesture("s-c", -110, 3, shot = "swipe-01-settle-mid")
	testing.expect(t, sbg_settled_now(&g_app, c), "swipe left settles")
	sc_shot("swipe-02-settled")

	// 2. Right marks a finished, read session unread.
	d := find_agent_idx_by_id(&g_app, "s-d")
	g_app.agents[d].status_completed_at = diri_now_unix()
	g_app.agents[d].has_reply = false
	testing.expect(t, status_can_mark_unread(&g_app, d), "d can be marked unread")
	sw_gesture("s-d", 110, -2, shot = "swipe-03-unread-mid")
	testing.expect(t, g_app.agents[d].has_reply, "swipe right marks unread")
	sc_shot("swipe-04-unread")

	// 3. Right on a row with nothing to mark only rubber-bands; a cancelled swipe does nothing.
	e := find_agent_idx_by_id(&g_app, "s-e")
	sw_gesture("s-e", 200, 0, shot = "swipe-05-nothing-right")
	testing.expect(t, !g_app.agents[e].has_reply, "nothing to mark")
	sw_gesture("s-e", -150, 0, end = .Cancelled)
	testing.expect(t, !sbg_settled_now(&g_app, e), "cancelled swipe does nothing")

	// 4. A vertical gesture over a row scrolls and never swipes; a wheel (no phase) never swipes.
	sw_gesture("s-e", 6, -120)
	testing.expect(t, !sbg_settled_now(&g_app, e), "vertical gesture is a scroll")
	testing.expect_value(t, g_app.sb_swipe.ate, false)
	x, y := sc_at("s-e")
	for _ in 0 ..< 10 do sc_frame(Event{kind = .Scroll, x = x, y = y, dx = -20, key = Key_Code(1)})
	sc_settle(10)
	testing.expect(t, !sbg_settled_now(&g_app, e), "no phase, no swipe")
}
