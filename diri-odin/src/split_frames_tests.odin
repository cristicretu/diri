package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Opening, moving and closing split panes by mouse and keyboard through the real app_frame (headless Metal,
// the fixture of sidebar_close_tests.odin). DIRI_SIDEBAR_PNG=<dir> also writes the frames.

// The split on screen, pane by pane: session letters, + for a ⌘D pane, > for a shell, the focused one in [].
@(private = "file")
sf_panes :: proc() -> string {
	si := split_active_index(&g_app)
	if si < 0 do return fmt.tprintf("[%s]", sc_open())
	sp := &g_app.splits[si]
	b := strings.builder_make(context.temp_allocator)
	for pi in 0 ..< sp.pane_count {
		if pi == sp.focused do strings.write_byte(&b, '[')
		if split_is_draft(sp, pi) do strings.write_byte(&b, '+')
		else if row_kind(&g_app.agents[sp.panes[pi]]) == .Terminal do strings.write_byte(&b, '>')
		else do strings.write_string(&b, agent_id(&g_app.agents[sp.panes[pi]])[2:])
		if pi == sp.focused do strings.write_byte(&b, ']')
	}
	return strings.to_string(b)
}

// Drags from a point in the sidebar to `x`, `y`.
@(private = "file")
sf_carry :: proc(fx, fy, x, y: f32, drop := true) {
	sc_frame(Event{kind = .Mouse_Down, x = fx, y = fy, key = Key_Code(1)})
	for k in 1 ..= 10 do sc_frame(Event{kind = .Mouse_Move, x = fx + (x - fx) * f32(k) / 10, y = fy + (y - fy) * f32(k) / 10})
	sc_settle(20)
	if !drop do return
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(40)
}

// Sessions that are not in Closed.
@(private = "file")
sf_listed :: proc() -> (n: int) {
	for i in 0 ..< g_app.agent_count do if !sbg_closed_now(&g_app, i) do n += 1
	return
}

// Middle of the sidebar row for pane `pi` of the split on screen.
@(private = "file")
sf_row :: proc(pi: int) -> (x, y: f32) {
	sg := sc_geom()
	si := split_active_index(&g_app)
	for &g in sg.sbg.splits[:sg.sbg.split_n] do if g.si == si && pi < g.n {
		r := sg.rows[g.ri + pi].r
		return r.x + r.w * 0.4, r.y + r.h * 0.5
	}
	return
}

@(private = "file")
sf_middle :: proc(x, y: f32) {
	sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	sc_settle(3)
}

@(test)
test_split_mouse_and_keys_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-frames-%d", #directory, os.get_pid())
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
		for i := g_app.agent_count - 1; i >= 0; i -= 1 do if row_kind(&g_app.agents[i]) == .Terminal do close_session_at(&g_app, i, false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.splits = {}
		g_app.split_left_n = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	// Drag a row in: beside, then below one pane, then along the bottom of everything.
	x, y := sc_at("s-c")
	sf_carry(x, y, 1000, 400, drop = false)
	sc_shot("split-01-right")
	sc_frame(Event{kind = .Mouse_Up, x = 1000, y = 400})
	sc_settle(40)
	testing.expect_value(t, sf_panes(), "a[c]")
	x, y = sc_at("s-d")
	pr := g_app.split_vis.pane_rects[1]
	sf_carry(x, y, pr.x + pr.w * 0.5, pr.y + pr.h * 0.85, drop = false)
	sc_shot("split-02-below-one")
	sc_frame(Event{kind = .Mouse_Up, x = pr.x + pr.w * 0.5, y = pr.y + pr.h * 0.85})
	sc_settle(40)
	testing.expect_value(t, sf_panes(), "ac[d]")
	testing.expect_value(t, g_app.split_vis.pane_rects[2].x, g_app.split_vis.pane_rects[1].x)
	sc_shot("split-03-dropped")
	x, y = sc_at("s-e")
	sf_carry(x, y, 650, 750, drop = false)
	sc_shot("split-04-whole-bottom")

	// Escape puts it back; letting go afterwards does nothing.
	sc_key(.Escape)
	sc_frame(Event{kind = .Mouse_Up, x = 650, y = 750})
	sc_settle(60)
	testing.expect_value(t, sf_panes(), "ac[d]")
	testing.expect(t, g_app.sb_drag.phase == nil)

	// Middle-click on a row, a pane's title, its ✕, and ⌘W: the session closes, its neighbour takes over,
	// and ⇧⌘T brings it back in its place.
	n := sf_listed()
	x, y = sf_row(1)
	sf_middle(x, y)
	testing.expect_value(t, sf_panes(), "a[d]")
	testing.expect_value(t, sf_listed(), n - 1)
	sf_middle(g_app.split_vis.pane_rects[0].x + 120, g_app.split_vis.pane_rects[0].y + 20)
	testing.expect_value(t, sf_panes(), "[d]")
	testing.expect_value(t, sf_listed(), n - 2)
	sc_key(.T, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, sf_panes(), "[a]d")
	sc_key(.W, MOD_CMD) // two panes: the session closes and the other one fills the window
	testing.expect_value(t, sf_panes(), "[d]")
	testing.expect_value(t, sf_listed(), n - 2)
	sc_key(.T, MOD_CMD | MOD_SHIFT)
	sc_key(.T, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, sf_panes(), "a[c]d")
	r := toolbar_pane_close(g_app.split_vis.pane_rects[1], g_app.split_vis.sheet, g_app.split_vis.corner_r)
	x, y = r.x + 8, r.y + 8
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, sf_listed(), n - 1)
	sc_key(.T, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, sf_panes(), "a[c]d")
	testing.expect_value(t, sf_listed(), n)

	n = g_app.agent_count
	// Remove from split keeps the session.
	si := split_active_index(&g_app)
	split_pane_close(&g_app, si, 1)
	testing.expect_value(t, g_app.agent_count, n)
	sc_key(.T, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, sf_panes(), "a[c]d")

	// ⌘D, ⌘J in it, and ⌘J again beside that shell.
	sc_key(.D, MOD_CMD)
	testing.expect_value(t, sf_panes(), "ac[+]d")
	sc_key(.J, MOD_CMD)
	testing.expect_value(t, sf_panes(), "ac[>]d")
	sc_key(.J, MOD_CMD)
	testing.expect_value(t, sf_panes(), "ac>[>]d")
	sc_key(.D, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, sf_panes(), "ac>>[+]d")
	sc_settle(60)
	for r, k in g_app.split_vis.pane_rects[:6] do testing.expectf(t, g_app.split_vis.pane_folded[k] || (r.w >= SPLIT_PANE_MIN_W - 1 && r.h >= SPLIT_PANE_MIN_H - 1), "room to read: %v", r)
	x, y = sf_row(4)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(3)
	sc_shot("split-05-draft-part")

	// Six is the most: both keys say so and change nothing.
	n = g_app.agent_count
	g_keys.notice_t = 0
	sc_key(.D, MOD_CMD)
	testing.expect(t, g_keys.notice_t > 0, "⌘D says why")
	x, y = sf_row(0)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
	g_keys.notice_t = 0
	sc_key(.J, MOD_CMD)
	sc_shot("split-06-full")
	testing.expect(t, g_keys.notice_t > 0, "⌘J says why")
	testing.expect_value(t, g_app.agent_count, n)
	testing.expect_value(t, sf_panes(), "[a]c>>+d")

	// The ⌘D pane's row has a menu, and is carried like a session's: the pane itself moves, no other session does.
	x, y = sf_row(4)
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, sf_panes(), "ac>>[+]d")
	testing.expect_value(t, g_app.ctx_menu.target_kind, Ctx_Target_Kind.Split)
	sc_key(.Escape)
	x, y = sf_row(4)
	sf_carry(x, y, 1000, 400)
	testing.expect_value(t, sf_panes(), "ac>>d[+]")
	// Its page is the home one, whose title bar must not go over the bars the panes drew.
	g_app.skin = .Mac_OS_X_Aqua
	sc_settle(3)
	sh := g_app.split_vis.sheet
	for q in g_sc.quads[:g_sc.qc] do testing.expectf(t, q.kind != QUAD_SKIN_SURFACE || q.h > 80 || q.w < sh.w - 4 || q.x < sh.x - 1 || q.y > sh.y + 1, "a bar over every pane (%.0f,%.0f %.0fx%.0f)", q.x, q.y, q.w, q.h)
	g_app.skin = .Default
	sc_settle(3)
	sc_key(.W, MOD_CMD)
	testing.expect_value(t, g_app.splits[split_active_index(&g_app)].pane_count, 5)
}
