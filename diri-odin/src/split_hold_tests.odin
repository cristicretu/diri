package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Holding a pane: where it would land (split_layout.odin), and the same through the real app_frame, headless.
// DIRI_SIDEBAR_PNG=<dir> also writes frames, some of them on the way.

@(test)
test_split_hold_targets :: proc(t: ^testing.T) {
	// [0 | 1 | 2], each a third of 1200.
	t3 := sx_leaf(0)
	t3 = sx_beside(&t3, 0, 1, .Right)
	t3 = sx_beside(&t3, -1, 2, .Right)
	lay := sx_solve(&t3, 1200, 800)
	for p in 0 ..< 3 do testing.expectf(t, abs(lay.r[p].w - 400) < 1, "equal thirds: %v", lay.r[p])

	a := sx_aim(&t3, 0, true, 1200, 800)
	testing.expect(t, sx_target(&a, 200, 400).home, "where it was")
	h := sx_target(&a, 1190, 400)
	testing.expect(t, !h.home)
	panes: [SX_PANES]int
	n := sx_panes(&h.tree, &panes)
	testing.expect(t, n == 3 && panes[0] == 1 && panes[1] == 2 && panes[2] == 0, "last")

	// A foreign session: full means trade only.
	b := sx_aim(&t3, SX_HELD, false, 1200, 800)
	h = sx_target(&b, 600, 790)
	testing.expect(t, !h.home && sx_count(&h.tree) == 4)
	h = sx_target(&b, 600, 400) // the middle of a pane: it takes its place
	testing.expect(t, h.gone == 1 && sx_count(&h.tree) == 3)

	// Wherever the pointer goes, every pane is there once and what is shown is under it or is home.
	for x := f32(4); x < 1200; x += 37 do for y := f32(4); y < 800; y += 41 {
		for aim in ([2]^Sx_Aim{&a, &b}) {
			hit := sx_target(aim, x, y)
			k := sx_panes(&hit.tree, &panes)
			seen: [SX_PANES]int
			for p in panes[:k] do seen[p] += 1
			for c in seen do testing.expect(t, c <= 1)
			testing.expect(t, k >= 3 || hit.home)
		}
	}
}

@(private = "file")
hf_order :: proc() -> string {
	si := split_active_index(&g_app)
	if si < 0 do return sc_open()
	b := strings.builder_make(context.temp_allocator)
	sp := &g_app.splits[si]
	for pi in 0 ..< sp.pane_count do strings.write_string(&b, split_is_draft(sp, pi) ? "+" : agent_id(&g_app.agents[sp.panes[pi]])[2:])
	return strings.to_string(b)
}

@(private = "file")
hf_move :: proc(fx, fy, x, y: f32, steps := 12) {
	for k in 1 ..= steps do sc_frame(Event{kind = .Mouse_Move, x = fx + (x - fx) * f32(k) / f32(steps), y = fy + (y - fy) * f32(k) / f32(steps)})
	if h := &g_app.split_vis.hold; h.later > 0 do h.later = g_app.elapsed_sec // these frames take no time: the wait is over
}

@(private = "file")
hf_down :: proc(x, y: f32, n := 1) {sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(n)})}

@(private = "file")
hf_up :: proc(x, y: f32) {sc_frame(Event{kind = .Mouse_Up, x = x, y = y})}

@(private = "file")
hf_title :: proc(id: string) -> (x, y: f32) {
	_, pi := find_split_for_agent(&g_app, find_agent_idx_by_id(&g_app, id))
	r := g_app.split_vis.pane_rects[max(pi, 0)]
	if s := &g_bc.slots[max(pi, 0)]; s.lay.n > 0 && r.y <= g_app.split_vis.sheet.y + 0.5 {
		n := s.lay.crumbs[s.lay.n - 1].r
		return n.x + min(20, n.w * 0.5), r.y + 18
	}
	return r.x + 90, r.y + 18
}

@(private = "file")
hf_name :: proc(id, title: string) {
	a := &g_app.agents[find_agent_idx_by_id(&g_app, id)]
	a.title_len = copy(a.title_buf[:], title)
	for &th in g_app.client.state.threads do if th.id == id do th.title = strings.clone(title)
}

@(private = "file")
hf_whole :: proc(t: ^testing.T, what: string) {
	si := split_active_index(&g_app)
	if si < 0 do return
	sp, vis := &g_app.splits[si], &g_app.split_vis
	testing.expectf(t, split_tree_valid(sp), "%s: one tree", what)
	area: f32
	for pi in 0 ..< sp.pane_count do area += vis.pane_rects[pi].w * vis.pane_rects[pi].h
	testing.expectf(t, abs(area - vis.sheet.w * vis.sheet.h) < vis.sheet.w * 4, "%s: the panes fill the sheet: %.0f of %.0f", what, area, vis.sheet.w * vis.sheet.h)
	testing.expectf(t, !split_motion_busy(vis) && vis.gap_sp.value == 0, "%s: at rest", what)
}

@(test)
test_split_hold_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-hold-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	g_sc.talk = true
	defer {
		g_sc.talk = false
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.splits = {}
		g_app.split_left_n, g_app.split_past_n = 0, 0
		split_motion_clear(&g_app.split_vis)
		split_hold_end(&g_app)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	hf_name("s-b", "Investigate why the checkout page times out on the first request after a deploy")
	hf_name("s-c", "Investigate why the checkout page times out when the cart has more than fifty items")

	// In from the sidebar: the session on screen makes room.
	x, y := sc_at("s-b")
	hf_down(x, y)
	hf_move(x, y, 900, 400)
	sc_settle(4)
	sc_shot("hold-01-in-moving")
	sc_settle(40)
	sc_shot("hold-02-in")
	testing.expect(t, g_app.split_vis.hold.staged && g_app.split_vis.hold.solo)
	hf_up(900, 400)
	sc_settle(5)
	sc_shot("hold-03-landing")
	sc_settle(60)
	testing.expect_value(t, hf_order(), "ab")
	hf_whole(t, "in from the sidebar")
	testing.expect(t, sbsel_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a")
	_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-b"), find_agent_idx_by_id(&g_app, "s-a"), .Right)
	_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-c"), find_agent_idx_by_id(&g_app, "s-b"), .Below)
	sc_settle(60)
	hf_whole(t, "three panes")
	sc_shot("hold-04-three")

	// By its title to the other side and back with ⌘Z.
	x, y = hf_title("s-a")
	hf_down(x, y)
	hf_move(x, y, 1060, 300)
	sc_settle(6)
	sc_shot("hold-05-title-moving")
	sc_settle(40)
	sc_shot("hold-06-title")
	hf_up(1060, 300)
	sc_settle(60)
	testing.expectf(t, hf_order() != "abc", "moved: %s", hf_order())
	hf_whole(t, "by its title")
	sc_shot("hold-07-dropped")
	testing.expect(t, sbsel_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "abc")

	// Beside the name in the top row it is the window: the pane is focused and stays where it is.
	{
		si := split_active_index(&g_app)
		sp, vis := &g_app.splits[si], &g_app.split_vis
		_, pa := find_split_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
		_, pc := find_split_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-c"))
		r := vis.pane_rects[pa]
		ex := split_title_right(vis, sp, r, vis.sheet, vis.corner_r) - SPLIT_TITLE_GAP * 0.5
		x, y = hf_title("s-a")
		testing.expect(t, split_title_holds(&g_app, si, pa, x))
		testing.expect(t, !split_title_holds(&g_app, si, pa, ex))
		testing.expect(t, split_title_holds(&g_app, si, pc, vis.pane_rects[pc].x + vis.pane_rects[pc].w * 0.6), "a lower title is the pane all along")
		hf_down(ex, y, 2)
		hf_up(ex, y)
		sc_settle(20)
		testing.expect(t, !split_is_big(sp, vis))
		hf_down(ex, y)
		hf_move(ex, y, 1060, 300)
		sc_settle(10)
		testing.expect(t, !vis.hold.on)
		hf_up(1060, 300)
		sc_settle(20)
		testing.expect_value(t, hf_order(), "abc")
		testing.expect_value(t, sp.focused, pa)
		hf_name("s-a", "A very long name for a session that goes on well past the end of its own title row and then some more")
		sc_settle(20)
		testing.expect(t, !split_title_holds(&g_app, si, pa, split_title_right(vis, sp, vis.pane_rects[pa], vis.sheet, vis.corner_r) - SPLIT_TITLE_GAP * 0.5))
		sc_shot("hold-18-long-name")
	}

	// Escape puts it back.
	x, y = hf_title("s-c")
	hf_down(x, y)
	hf_move(x, y, 400, 300)
	sc_settle(20)
	sc_key(.Escape)
	hf_up(400, 300)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "abc")
	hf_whole(t, "Escape")

	// Into the list: out of the split. From the list between its rows: into it.
	x, y = hf_title("s-b")
	ex, ey := sc_at("s-e")
	hf_down(x, y)
	hf_move(x, y, ex, ey + 12)
	sc_settle(40)
	sc_shot("hold-08-out-list")
	hf_up(ex, ey + 12)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "ac")
	hf_whole(t, "out into the list")
	sc_shot("hold-09-out-done")
	x, y = sc_at("s-d")
	sg := sc_geom()
	gr := sg.sbg.splits[0].r
	hf_down(x, y)
	hf_move(x, y, x, gr.y + gr.h * 0.5)
	sc_settle(40)
	sc_shot("hold-10-join-list")
	hf_up(x, gr.y + gr.h * 0.5)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "adc")
	hf_whole(t, "joined in the list")
	testing.expect(t, sbsel_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "ac")

	// Big and back; the map goes there.
	x, y = hf_title("s-a")
	hf_down(x, y)
	hf_up(x, y)
	hf_down(x, y, 2)
	hf_up(x, y)
	sc_settle(5)
	sc_shot("hold-11-big-moving")
	sc_settle(60)
	_, pi := find_split_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	testing.expect_value(t, g_app.split_vis.pane_rects[pi].w, g_app.split_vis.sheet.w)
	sc_shot("hold-12-big")
	sc_key(.Enter, MOD_CMD | MOD_SHIFT)
	sc_settle(60)
	hf_whole(t, "all again")

	// A pane changes state: nothing moves.
	was := g_app.split_vis.pane_rects
	g_app.agents[find_agent_idx_by_id(&g_app, "s-c")].status_failed_at = diri_now_unix()
	sc_settle(10)
	testing.expect(t, was == g_app.split_vis.pane_rects)

	// Light, with one of them in hand and another failed.
	g_app.dark_mode = false
	sc_settle(4)
	sc_shot("hold-15-light")
	x, y = hf_title("s-a")
	hf_down(x, y)
	hf_move(x, y, 800, 420)
	sc_settle(3)
	sc_shot("hold-16-light-moving")
	sc_settle(40)
	sc_shot("hold-17-light-held")
	sc_key(.Escape)
	hf_up(800, 420)
	g_app.dark_mode = true
	sc_settle(60)
	testing.expect_value(t, hf_order(), "ac")

	// A divider, down to a title.
	d := g_app.split_vis.seam_line[0]
	if testing.expect(t, d.w > 0) {
		sx, sy := d.x, d.y + d.h * 0.5
		// Away from the half and back, through the app's own events: one tap, and the line is there on that frame.
		haptic_test_begin()
		hf_down(sx, sy)
		hf_move(sx, sy, sx + 40, sy)
		testing.expect_value(t, len(g_haptic_taps), 0)
		testing.expect_value(t, g_app.split_vis.seam_line[0].x, sx + 40)
		sc_frame(Event{kind = .Mouse_Move, x = sx + 4, y = sy})
		testing.expect_value(t, len(g_haptic_taps), 1)
		testing.expect_value(t, g_app.split_vis.seam_line[0].x, sx)
		sc_frame(Event{kind = .Mouse_Move, x = sx + 3, y = sy, mods = MOD_ALT})
		testing.expect_value(t, g_app.split_vis.seam_line[0].x, sx + 3)
		hf_move(sx + 40, sy, sx, sy)
		hf_up(sx, sy)
		testing.expect_value(t, len(g_haptic_taps), 2)
		haptic_test_end()
		sc_settle(20)
		hf_down(sx, sy)
		hf_move(sx, sy, sx + 180, sy)
		sc_shot("hold-13-divider")
		testing.expectf(t, abs(g_app.split_vis.seam_line[0].x - (sx + 180)) < SPLIT_MAGNET + 1, "under the pointer: %.1f of %.1f", g_app.split_vis.seam_line[0].x, sx + 180)
		hf_move(sx + 180, sy, 1070, sy)
		sc_settle(20)
		sc_shot("hold-14-folded")
		hf_up(1070, sy)
		sc_settle(40)
		folded := false
		for k in 0 ..< 2 do folded ||= g_app.split_vis.pane_folded[k]
		testing.expect(t, folded, "only its title")
	}

	// ── New sessions ──
	g_app.splits = {}
	g_app.split_past_n = 0
	split_motion_clear(&g_app.split_vis)
	split_hold_end(&g_app)
	if !sc_reset(t, home) do return
	sc_settle(20)
	draft_row :: proc() -> (x, y: f32, ok: bool) {
		sg := sc_geom()
		for row in sg.rows[:sg.row_count] do if row.kind == .Draft do return row.r.x + 70, row.r.y + row.r.h * 0.5, true
		return
	}
	typed :: proc() -> string {return field_str(&g_app.composer_field)}

	// Its pane, by its name: to the other side and back with ⌘Z. What is typed in it goes along.
	testing.expect(t, split_open_draft(&g_app, .Row))
	sc_settle(60)
	sc_text("look at the flaky test")
	testing.expect_value(t, hf_order(), "a+")
	vis := &g_app.split_vis
	n := vis.draft_name[1]
	x, y = n.x + n.w * 0.5, n.y + n.h * 0.5
	testing.expect(t, n.w > 40 && split_title_holds(&g_app, split_active_index(&g_app), 1, x))
	testing.expect(t, !split_title_holds(&g_app, split_active_index(&g_app), 1, n.x + n.w + 30))
	hf_down(x, y)
	hf_move(x, y, 420, 420)
	sc_settle(30)
	sc_shot("hold-20-draft-held")
	testing.expect(t, vis.hold.on && vis.hold.staged)
	hf_up(420, 420)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "+a")
	testing.expect_value(t, typed(), "look at the flaky test")
	hf_whole(t, "a draft moved")
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a+")
	testing.expect_value(t, typed(), "look at the flaky test")

	// Into the list: its project's draft, with its words. ⌘Z makes it the pane again.
	n = vis.draft_name[1]
	x, y = n.x + n.w * 0.5, n.y + n.h * 0.5
	ex, ey = sc_at("s-e")
	hf_down(x, y)
	hf_move(x, y, ex, ey + 12)
	sc_settle(20)
	sc_shot("hold-21-draft-out")
	hf_up(ex, ey + 12)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a")
	dx, dy, has := draft_row()
	testing.expect(t, has, "listed")
	testing.expect_value(t, home_draft_count(&g_app), 1)
	sc_shot("hold-22-draft-listed")
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	si := split_active_index(&g_app)
	if testing.expect(t, si >= 0) {
		testing.expect_value(t, hf_order(), "a+")
		focus_split_pane(&g_app, si, 1)
		sc_settle(10)
		testing.expect_value(t, typed(), "look at the flaky test")
		testing.expect_value(t, home_draft_count(&g_app), 0)
		split_pane_close(&g_app, si, 1)
		sc_settle(60)
	}
	testing.expect_value(t, hf_order(), "a")

	// Its row, beside the session on screen.
	dx, dy, has = draft_row()
	testing.expect(t, has)
	hf_down(dx, dy)
	hf_up(dx, dy)
	sc_settle(10)
	testing.expect(t, g_app.active_agent < 0 && typed() == "look at the flaky test", "a click opens it")
	sc_click("s-a")
	dx, dy, has = draft_row()
	hf_down(dx, dy)
	hf_move(dx, dy, 1060, 420)
	sc_settle(4)
	sc_shot("hold-23-draft-row-moving")
	sc_settle(30)
	sc_shot("hold-24-draft-row")
	hf_up(1060, 420)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a+")
	testing.expect_value(t, typed(), "look at the flaky test")
	_, _, has = draft_row()
	testing.expect(t, !has, "in one place only")
	hf_whole(t, "a draft brought in")
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a")
	testing.expect_value(t, home_draft_count(&g_app), 1)

	// A session beside the new-session page; Escape leaves the page as it was.
	dx, dy, has = draft_row()
	hf_down(dx, dy)
	hf_up(dx, dy)
	sc_settle(10)
	for drop in ([2]bool{false, true}) {
		x, y = sc_at("s-b")
		hf_down(x, y)
		hf_move(x, y, 1060, 420)
		sc_settle(30)
		if !drop {
			sc_shot("hold-25-beside-home")
			testing.expect(t, vis.hold.staged)
			sc_key(.Escape)
		}
		hf_up(1060, 420)
		sc_settle(80)
		if drop do break
		testing.expect(t, g_app.active_agent < 0 && split_active_index(&g_app) < 0)
		testing.expect_value(t, typed(), "look at the flaky test")
		testing.expect_value(t, home_draft_count(&g_app), 1)
	}
	testing.expect_value(t, hf_order(), "+b")
	hf_whole(t, "beside the page")
	sc_shot("hold-26-beside-home-done")
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect(t, g_app.active_agent < 0 && split_active_index(&g_app) < 0)
	testing.expect_value(t, typed(), "look at the flaky test")

	// A session onto the middle of a new one takes its place; the words are kept.
	sc_click("s-a")
	dx, dy, has = draft_row()
	hf_down(dx, dy)
	hf_move(dx, dy, 1060, 420)
	hf_up(1060, 420)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "a+")
	r := vis.pane_rects[1]
	x, y = sc_at("s-c")
	hf_down(x, y)
	hf_move(x, y, r.x + r.w * 0.5, r.y + r.h * 0.5)
	hf_up(r.x + r.w * 0.5, r.y + r.h * 0.5)
	sc_settle(60)
	testing.expect_value(t, hf_order(), "ac")
	if i := home_draft_find(&g_app, 0); testing.expect(t, i >= 0) do testing.expect_value(t, hd_text(&g_app.home_drafts.d[i]), "look at the flaky test")

	// ── The menu on the map: the whole split ──
	menu :: proc(x, y: f32) {
		sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
		sc_settle(12)
	}
	pick :: proc(t: ^testing.T, act: Ctx_Action) {
		items: [CTX_MENU_MAX]Ctx_Menu_Item
		n := build_ctx_menu_items(&g_app, &items)
		found := false
		for it in items[:n] do found ||= it.action == act
		testing.expectf(t, found, "%v is offered", act)
		execute_ctx_action(&g_app, act)
		sc_key(.Escape)
		sc_settle(60)
	}
	map_at :: proc() -> (x, y: f32) {
		sg := sc_geom()
		m := sg.sbg.splits[0].map_r
		return m.x + m.w * 0.5, m.y + m.h * 0.5
	}
	g_app.split_past_n = 0
	testing.expect(t, split_put(&g_app, find_agent_idx_by_id(&g_app, "s-d"), find_agent_idx_by_id(&g_app, "s-a"), .Right))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "adc")
	menu(map_at())
	testing.expect_value(t, g_app.ctx_menu.target_kind, Ctx_Target_Kind.Split_Whole)
	sc_shot("hold-30-map-menu")
	pick(t, .Split_Turn)
	testing.expect(t, abs(vis.pane_rects[0].w - vis.sheet.w) < 1 && vis.pane_rects[1].y > vis.pane_rects[0].y, "stacked")
	hf_whole(t, "stacked")
	sc_shot("hold-31-stacked")
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect(t, vis.pane_rects[1].x > vis.pane_rects[0].x, "side by side again")
	g_app.splits[split_active_index(&g_app)].nodes[0].ratio = 0.5
	sc_settle(60)
	menu(map_at())
	pick(t, .Pane_Even)
	for q in vis.pane_rects[:3] do testing.expectf(t, abs(q.w - vis.sheet.w / 3) < 2, "a third: %v", q)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	menu(map_at())
	for it in items[:build_ctx_menu_items(&g_app, &items)] do testing.expect(t, it.action != .Pane_Even, "even already")
	pick(t, .Split_Apart)
	testing.expect_value(t, hf_order(), "d")
	testing.expect(t, split_active_index(&g_app) < 0)
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "adc")

	// The map in the title of a pane that is big has the same menu.
	split_toggle_big(&g_app, split_active_index(&g_app), 1)
	sc_settle(60)
	c := toolbar_pane_close(vis.sheet, vis.sheet, vis.corner_r)
	menu(c.x - 20, c.y + 12)
	testing.expect_value(t, g_app.ctx_menu.target_kind, Ctx_Target_Kind.Split_Whole)
	sc_shot("hold-32-title-map-menu")
	pick(t, .Pane_Big)
	hf_whole(t, "all shown")

	// Taken apart with a new session in it: that goes on as a draft, and ⌘Z has all of it back.
	testing.expect(t, split_open_draft(&g_app, .Row))
	sc_settle(60)
	was_order := strings.clone(hf_order())
	defer delete(was_order)
	n_drafts := home_draft_count(&g_app)
	menu(map_at())
	pick(t, .Split_Apart)
	testing.expect(t, split_active_index(&g_app) < 0 && g_app.active_agent < 0, "the new session stays on screen")
	testing.expect_value(t, home_draft_count(&g_app), n_drafts)
	testing.expect(t, split_past_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), was_order)
	testing.expect_value(t, home_draft_count(&g_app), n_drafts)
	hf_whole(t, "put back")

	// ── A split a child opened stays under its parent ──
	g_app.splits = {}
	g_app.split_past_n = 0
	split_motion_clear(&g_app.split_vis)
	if !sc_reset(t, home) do return
	for id in ([3]string{"s-b", "s-c", "s-d"}) {
		a := &g_app.agents[find_agent_idx_by_id(&g_app, id)]
		a.parent_id_len = copy(a.parent_id_buf[:], "s-a")
		for &th in g_app.client.state.threads do if th.id == id {
			delete(th.parent_id)
			th.parent_id = strings.clone("s-a")
		}
	}
	sbg_mark_dirty(&g_app, true)
	sc_settle(20)
	tree :: proc() -> string { // "a 1b 1(+": depth, ( beside, . the line ends here
		b := strings.builder_make(context.temp_allocator)
		sg := sc_geom()
		for row, ri in sg.rows[:sg.row_count] {
			if row.kind != .Agent && row.kind != .Split do continue
			m := sg.sbg.meta[ri]
			if m.depth > 0 do fmt.sbprintf(&b, "%d", m.depth)
			if m.beside do strings.write_byte(&b, '(')
			strings.write_string(&b, row.kind == .Split ? "+" : agent_id(&g_app.agents[row.agent_idx])[2:])
			if m.depth > 0 && m.last do strings.write_byte(&b, '.')
			strings.write_byte(&b, ' ')
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, tree(), "a 1b 1c 1d. e f g h ")
	sc_click("s-c")
	testing.expect(t, split_open_draft(&g_app, .Row))
	sc_settle(60)
	testing.expect_value(t, tree(), "a 1b 1c 1(+ 1d. e f g h ")
	sc_shot("hold-40-child-split")
	split_pane_close(&g_app, split_active_index(&g_app), 1)
	sc_settle(60)
	idx :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}
	testing.expect(t, split_put(&g_app, idx("s-e"), idx("s-d"), .Right))
	sc_settle(60)
	testing.expect_value(t, tree(), "a 1b 1c 1d. 1(e. f g h ")
	split_take_apart(&g_app, split_active_index(&g_app))
	sc_settle(60)
	// With its parent in the same split it is still under it, and the other children follow.
	testing.expect(t, split_put(&g_app, idx("s-d"), idx("s-a"), .Right))
	sc_settle(60)
	testing.expect_value(t, tree(), "a 1d 1b 1c. e f g h ")
	sc_shot("hold-41-parent-and-child")

	// ── The rows of a split change places in the list ──
	g_app.splits = {}
	g_app.split_past_n = 0
	split_motion_clear(&g_app.split_vis)
	if !sc_reset(t, home) do return
	sc_click("s-b")
	testing.expect(t, split_put(&g_app, idx("s-c"), idx("s-b"), .Right))
	testing.expect(t, split_put(&g_app, idx("s-d"), idx("s-c"), .Below))
	sc_click("s-b")
	sc_settle(60)
	testing.expect_value(t, hf_order(), "bcd")
	shape := g_app.split_vis.pane_rects
	row_drag :: proc(id, to: string, off: f32, shot := "") {
		x, y := sc_at(id)
		_, ty := sc_at(to)
		hf_down(x, y)
		hf_move(x, y, x, ty + off)
		sc_settle(40)
		if len(shot) > 0 do sc_shot(shot)
		hf_up(x, ty + off)
		sc_settle(60)
	}
	row_drag("s-d", "s-b", 0, "hold-42-rows-turn")
	testing.expect_value(t, hf_order(), "dbc")
	testing.expect_value(t, g_app.active_agent, idx("s-b"))
	hf_whole(t, "reordered in the list")
	for r, k in g_app.split_vis.pane_rects[:3] do testing.expectf(t, abs(r.x - shape[k].x) < 1 && abs(r.y - shape[k].y) < 1 && abs(r.w - shape[k].w) < 1, "the places stay: %v %v", r, shape[k])
	sc_shot("hold-43-rows-turned")
	testing.expect(t, sbsel_undo(&g_app))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "bcd")
	row_drag("s-b", "s-c", 0)
	testing.expect_value(t, hf_order(), "cbd")
	row_drag("s-b", "s-b", 6) // hardly moved: as it was
	testing.expect_value(t, hf_order(), "cbd")
	// Escape puts it back.
	{
		x, y := sc_at("s-c")
		_, ty := sc_at("s-d")
		hf_down(x, y)
		hf_move(x, y, x, ty)
		sc_key(.Escape)
		sc_settle(60)
		testing.expect_value(t, hf_order(), "cbd")
		hf_up(x, ty)
	}
	// Not on screen.
	sc_click("s-a")
	sc_settle(30)
	row_drag("s-d", "s-c", 0)
	testing.expect_value(t, sc_open(), "a")
	sc_click("s-b")
	sc_settle(60)
	testing.expect_value(t, hf_order(), "dcb")
	// A new session's pane too.
	testing.expect(t, split_open_draft(&g_app, .Row))
	sc_settle(60)
	testing.expect_value(t, hf_order(), "dcb+")
	{
		sg := sc_geom()
		r: Rect
		for row in sg.rows[:sg.row_count] do if row.kind == .Split do r = row.r
		x, y := r.x + 60, r.y + r.h * 0.5
		_, ty := sc_at("s-c")
		hf_down(x, y)
		hf_move(x, y, x, ty)
		sc_settle(40)
		hf_up(x, ty)
		sc_settle(60)
		testing.expect_value(t, hf_order(), "d+cb")
	}
	// A pair, either one: every height of the pointer gives one answer, and out of it there is a way back.
	for who in ([2]string{"s-b", "s-c"}) {
		g_app.splits = {}
		g_app.split_past_n = 0
		split_motion_clear(&g_app.split_vis)
		if !sc_reset(t, home) do return
		sc_click("s-b")
		testing.expect(t, split_put(&g_app, idx("s-c"), idx("s-b"), .Right))
		sc_settle(60)
		x, y := sc_at(who)
		_, top := sc_at("s-b")
		hf_down(x, y)
		for at := top - 80; at < top + 160; at += 9 {
			hf_move(x, at, x, at, 2)
			sc_settle(10)
			h := &g_app.split_vis.hold
			a := [3]int{h.out ? 1 : 0, h.join, h.join_at}
			for _ in 0 ..< 3 {
				hf_move(x, at, x, at, 1)
				sc_settle(3)
				b := [3]int{h.out ? 1 : 0, h.join, h.join_at}
				testing.expectf(t, a == b, "%s at %v: %v then %v", who, at - top, a, b)
			}
		}
		_, ty := sc_at("s-a")
		hf_move(x, top + 150, x, ty)
		sc_settle(20)
		testing.expect(t, g_app.split_vis.hold.out)
		hf_move(x, ty, x, who == "s-b" ? top + 37 : top)
		sc_settle(20)
		hf_up(x, who == "s-b" ? top + 37 : top)
		sc_settle(60)
		testing.expect_value(t, hf_order(), "cb")
		hf_whole(t, "a pair turned")
	}

	// ── A split in a folded project ──
	g_app.splits = {}
	g_app.split_past_n = 0
	split_motion_clear(&g_app.split_vis)
	if !sc_reset(t, home) do return
	sc_click("s-b")
	testing.expect(t, split_put(&g_app, idx("s-c"), idx("s-b"), .Right))
	sc_click("s-g")
	sc_click("s-h")
	sc_settle(30)
	testing.expect_value(t, tree(), "a b c d e f g h ")
	g_app.groups[g_app.agents[idx("s-b")].group].collapsed = true
	g_app.sbc.hist_n = 0
	sbg_mark_dirty(&g_app, true)
	sc_settle(30)
	testing.expect_value(t, tree(), "g h ")
	g_app.agents[idx("s-c")].turn = .Working
	sbg_mark_dirty(&g_app, true)
	sc_settle(30)
	testing.expectf(t, tree() == "b c g h ", "one at work: both stay, in their order: %s", tree())
	sc_shot("hold-44-folded")
}

@(private = "file")
hf_has_composer_caret :: proc(quads: []Quad, tr: Rect) -> bool {
	if tr.w <= 0 || tr.h <= 0 do return false
	for i := len(quads) - 1; i >= 0; i -= 1 {
		c := quads[i]
		if c.kind < 0.5 && abs(c.w - 1.5) < 0.05 && abs(c.h - 18.0) < 0.5 &&
		   c.x >= tr.x - 1.5 && c.x <= tr.x + tr.w + 1.5 && c.y >= tr.y - 4.0 && c.y <= tr.y + tr.h + 4.0 &&
		   c.a > 0.01 {
			if c.clip_w > 0 && c.clip_h > 0 {
				if c.x + c.w <= c.clip_x || c.x >= c.clip_x + c.clip_w || c.y + c.h <= c.clip_y || c.y >= c.clip_y + c.clip_h {
					continue
				}
			}
			return true
		}
	}
	return false
}

// Holding a split pane (or dragging a session over the sheet) hides the caret while the pane is in
// hand, and must restore g_caret_hidden so the composer caret returns as soon as the drag ends.
@(test)
test_split_hold_restores_composer_caret :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-hold-caret-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}

	prev_tested := g_composer_smooth_tested
	prev_hidden := g_caret_hidden
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer {
		g_sc.png = ""
		if has_png do delete(png)
	}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	g_sc.talk = true
	defer {
		g_composer_smooth_tested = prev_tested
		g_caret_hidden = prev_hidden
		field_clear(&g_app.composer_field)
		g_sc.talk = false
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.splits = {}
		g_app.split_left_n, g_app.split_past_n = 0, 0
		split_motion_clear(&g_app.split_vis)
		split_hold_end(&g_app)
		composer_smooth_reset()
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	for smooth in ([2]bool{true, false}) {
		g_composer_smooth_tested = smooth
		composer_smooth_reset()
		field_clear(&g_app.composer_field)
		g_caret_hidden = false
		g_app.dark_mode = true
		g_app.splits = {}
		g_app.split_left_n, g_app.split_past_n = 0, 0
		split_motion_clear(&g_app.split_vis)
		split_hold_end(&g_app)

		sc_click("s-a")
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		g_caret.reset_at = diri_os_media_time()
		sc_frame()
		testing.expectf(t, hf_has_composer_caret(g_sc.quads[:g_sc.qc], g_composer_footer.text_r),
			"smooth=%v: composer caret visible before split hold", smooth)

		// Drag s-b from the sidebar onto the sheet (stages split_hold_live), then release to create a split.
		x, y := sc_at("s-b")
		hf_down(x, y)
		hf_move(x, y, 900, 400)
		sc_frame()
		testing.expectf(t, split_hold_live(&g_app), "smooth=%v: split hold is live while dragging", smooth)
		testing.expectf(t, !hf_has_composer_caret(g_sc.quads[:g_sc.qc], g_composer_footer.text_r),
			"smooth=%v: caret hidden while pane is in hand", smooth)
		testing.expectf(t, !g_caret_hidden, "smooth=%v: g_caret_hidden restored at end of frame", smooth)

		hf_up(900, 400)
		sc_settle(20)
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		g_caret.reset_at = diri_os_media_time()
		sc_frame()
		testing.expectf(t, !g_caret_hidden, "smooth=%v: g_caret_hidden false after drop", smooth)
		testing.expectf(t, hf_has_composer_caret(g_sc.quads[:g_sc.qc], g_composer_footer.text_r),
			"smooth=%v: composer caret returns in split after drop", smooth)

		if smooth {
			ev := Event{kind = .Text, text_len = len("Check the login race")}
			copy(ev.text[:], "Check the login race")
			sc_frame(ev)
			sc_settle(8)
			g_caret.reset_at = diri_os_media_time()
			sc_frame()
			sc_shot("caret-split-typed")
			testing.expectf(t, hf_has_composer_caret(g_sc.quads[:g_sc.qc], g_composer_footer.text_r),
				"smooth=true: composer caret visible after typing in split")
			field_clear(&g_app.composer_field)
		}

		// Switch back to a single chat: caret must still be visible.
		sc_click("s-c")
		g_app.beh.focused_id = ID_COMPOSER_INPUT
		g_caret.reset_at = diri_os_media_time()
		sc_frame()
		if smooth do sc_shot("caret-single-empty-dark")
		testing.expectf(t, hf_has_composer_caret(g_sc.quads[:g_sc.qc], g_composer_footer.text_r),
			"smooth=%v: composer caret visible in single chat after split hold", smooth)

		if smooth {
			g_app.dark_mode = false
			g_caret.reset_at = diri_os_media_time()
			sc_frame()
			sc_shot("caret-single-empty-light")
			g_app.dark_mode = true
		}
	}
}
