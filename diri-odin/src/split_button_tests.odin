package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The split button in each pane's header, through the real app_frame (headless Metal, the fixture of
// sidebar_close_tests.odin). DIRI_SIDEBAR_PNG=<dir> also writes the frames.

// The split on screen, pane by pane: session letters, + for a new-session pane, the focused one in [].
@(private = "file")
sb_panes :: proc() -> string {
	si := split_active_index(&g_app)
	if si < 0 do return fmt.tprintf("[%s]", sc_open())
	sp := &g_app.splits[si]
	b := strings.builder_make(context.temp_allocator)
	for pi in 0 ..< sp.pane_count {
		if pi == sp.focused do strings.write_byte(&b, '[')
		if split_is_draft(sp, pi) do strings.write_byte(&b, '+')
		else do strings.write_string(&b, agent_id(&g_app.agents[sp.panes[pi]])[2:])
		if pi == sp.focused do strings.write_byte(&b, ']')
	}
	return strings.to_string(b)
}

// Opens a split of the sessions `ids` laid out by `tree` (layout_store.odin), pane `focused` focused.
@(private = "file")
sb_layout :: proc(tree: string, focused: int, ids: ..string) {
	g_app.splits = {}
	g_app.split_left_n = 0
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"splits":[{{"focused":%d,"panes":[`, focused)
	for id, i in ids {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"k":"chat","id":"%s"}}`, id)
	}
	fmt.sbprintf(&b, `],"tree":%s}}]}}`, tree)
	layout_restore_from_bytes(&g_app, b.buf[:])
	select_agent(&g_app, find_agent_idx_by_id(&g_app, ids[focused]))
	sc_settle(40)
}

@(private = "file")
sb_click :: proc(r: Rect) {
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = cx, y = cy})
	sc_frame(Event{kind = .Mouse_Down, x = cx, y = cy, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = cx, y = cy})
	sc_settle(10)
}

@(private = "file")
sb_btn :: proc(pi: int) -> Rect {
	return g_app.split_vis.pane_btn_r[pi]
}

@(private = "file")
sb_hover :: proc(r: Rect) {
	sc_frame(Event{kind = .Mouse_Move, x = r.x + r.w * 0.5, y = r.y + r.h * 0.5})
	sc_settle(20)
}

@(private = "file")
sb_away :: proc() {
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 420})
	sc_settle(20)
}

// Picks a split menu item from the keyboard: Unsplit, Swap panes (two panes only), Remove from split.
@(private = "file")
sb_choose :: proc(act: Ctx_Action) {
	si := split_active_index(&g_app)
	n := 0
	if act == .Unsplit_Pane do n = si >= 0 && g_app.splits[si].pane_count == 2 ? 2 : 1
	for _ in 0 ..< n do sc_key(.Down)
	sc_key(.Enter)
	sc_settle(10)
}

@(private = "file")
sb_menu_open :: proc() -> bool {
	return behavior_is_open(&g_app.beh, ID_CONTEXT_MENU) && g_app.ctx_menu.target_kind == .Split
}

@(test)
test_split_button_acts_on_its_pane :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-button-%d", #directory, os.get_pid())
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
		g_app.splits = {}
		g_app.split_left_n = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	// Alex's case: stacked, the bottom pane focused. The top pane's button focuses the top pane and its
	// menu acts on it: Remove from split removes the top pane, not the one that had focus.
	COL :: `{"d":"col","r":0.5,"a":{"p":0},"b":{"p":1}}`
	ROW :: `{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}`
	sb_layout(COL, 1, "s-a", "s-b")
	testing.expect_value(t, sb_panes(), "a[b]")
	sb_click(sb_btn(0))
	testing.expect(t, sb_menu_open(), "the split menu opens")
	testing.expect_value(t, sb_panes(), "[a]b")
	// Anchored under the button that was clicked, right-aligned to it.
	b0 := sb_btn(0)
	testing.expectf(t, abs(g_app.ctx_menu.pos_y - (b0.y + b0.h + 6)) < 0.5, "menu %v,%v under %v", g_app.ctx_menu.pos_x, g_app.ctx_menu.pos_y, b0)
	testing.expectf(t, g_app.ctx_menu.pos_x < b0.x + b0.w && g_app.ctx_menu.pos_x + 120 > b0.x - 200, "menu x %v by %v", g_app.ctx_menu.pos_x, b0)
	sb_choose(.Unsplit_Pane)
	testing.expect_value(t, sb_panes(), "[b]")

	// Unsplit from an unfocused pane's button keeps that pane.
	sb_layout(ROW, 0, "s-a", "s-b")
	sb_click(sb_btn(1))
	testing.expect_value(t, sb_panes(), "a[b]")
	sb_choose(.Unsplit_All)
	testing.expect_value(t, sb_panes(), "[b]")

	// The focused pane's own button opens the same menu without moving focus.
	sb_layout(COL, 1, "s-a", "s-b")
	sb_click(sb_btn(1))
	testing.expect(t, sb_menu_open(), "the focused pane's menu opens")
	testing.expect_value(t, sb_panes(), "a[b]")
	sc_key(.Escape)
	sc_settle(10)

	// Every pane has a button at the right end of its own header, for 2 to 6 panes either way; each pane's
	// button removes that pane.
	Layout :: struct {
		tree: string,
		ids:  []string,
	}
	layouts := [?]Layout{
		{COL, {"s-a", "s-b"}},
		{ROW, {"s-a", "s-b"}},
		{`{"d":"col","r":0.5,"a":{"p":0},"b":{"d":"row","r":0.5,"a":{"p":1},"b":{"p":2}}}`, {"s-a", "s-b", "s-c"}},
		{`{"d":"row","r":0.5,"a":{"p":0},"b":{"d":"col","r":0.5,"a":{"p":1},"b":{"p":2}}}`, {"s-a", "s-b", "s-c"}},
		{`{"d":"row","r":0.5,"a":{"d":"col","r":0.5,"a":{"p":0},"b":{"p":1}},"b":{"d":"col","r":0.5,"a":{"p":2},"b":{"p":3}}}`, {"s-a", "s-b", "s-c", "s-d"}},
		{`{"d":"col","r":0.5,"a":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}},"b":{"d":"row","r":0.5,"a":{"p":2},"b":{"p":3}}}`, {"s-a", "s-b", "s-c", "s-d"}},
		{`{"d":"row","r":0.333,"a":{"d":"col","r":0.5,"a":{"p":0},"b":{"p":1}},"b":{"d":"row","r":0.5,"a":{"d":"col","r":0.5,"a":{"p":2},"b":{"p":3}},"b":{"d":"col","r":0.5,"a":{"p":4},"b":{"p":5}}}}`, {"s-a", "s-b", "s-c", "s-d", "s-e", "s-f"}},
	}
	for lay, li in layouts {
		n := len(lay.ids)
		last := n - 1
		sb_layout(lay.tree, last, ..lay.ids)
		si := split_active_index(&g_app)
		if !testing.expectf(t, si >= 0 && g_app.splits[si].pane_count == n, "layout %d: %d panes", li, n) do continue
		testing.expect(t, n < MAX_SPLIT_PANES || split_full(&g_app), "six panes is full")
		vis := &g_app.split_vis
		for pi in 0 ..< n {
			pr, b := vis.pane_rects[pi], sb_btn(pi)
			testing.expectf(t, b.w == TOOLBAR_BTN && b.h == TOOLBAR_BTN, "layout %d pane %d: a button %v", li, pi, b)
			testing.expectf(t, b.x >= pr.x && b.x + b.w <= pr.x + pr.w - 8 + 0.01 && b.y >= pr.y && b.y + b.h <= pr.y + 44, "layout %d pane %d: button %v in its header %v", li, pi, b, pr)
			// Same place in every header: 8 from the pane's right edge, unless the window's row pushes it in.
			if pr.y > vis.sheet.y + 0.5 do testing.expectf(t, abs(b.x + b.w - (pr.x + pr.w - 8)) < 0.01, "layout %d pane %d: button %v at the end of %v", li, pi, b, pr)
			testing.expectf(t, bc_trail_right(pi, 0) <= b.x, "layout %d pane %d: the title %v stops before the button %v", li, pi, bc_trail_right(pi, 0), b)
			for pj in 0 ..< n do if pj != pi do testing.expectf(t, !rect_contains(vis.pane_rects[pj], b.x + b.w * 0.5, b.y + b.h * 0.5), "layout %d: pane %d's button inside pane %d", li, pi, pj)
		}
		for pi in 0 ..< n - 1 {
			sb_layout(lay.tree, last, ..lay.ids)
			sb_click(sb_btn(pi))
			testing.expectf(t, sb_menu_open(), "layout %d pane %d: menu", li, pi)
			testing.expectf(t, g_app.splits[si].focused == pi, "layout %d pane %d: the clicked pane has focus", li, pi)
			gone := g_app.splits[si].panes[pi]
			sb_choose(.Unsplit_Pane)
			for pj in 0 ..< g_app.splits[si].pane_count do testing.expectf(t, g_app.splits[si].panes[pj] != gone, "layout %d: pane %d removed", li, pi)
			testing.expectf(t, find_agent_idx_by_id(&g_app, lay.ids[pi]) >= 0, "layout %d: the session stays", li)
		}
	}

	// The pointer over an unfocused pane's button: it is the one that shows hover and the tooltip.
	sb_layout(COL, 1, "s-a", "s-b")
	sb_hover(sb_btn(0))
	testing.expect_value(t, g_tip.cand_r, sb_btn(0))
	testing.expect_value(t, g_tip.cand_lbl, tr(g_app.locale, .Tip_Split_Menu))
	testing.expect_value(t, sb_panes(), "a[b]")
	sb_hover(sb_btn(1))
	testing.expect_value(t, g_tip.cand_r, sb_btn(1))
	sb_away()

	// Two new-session panes, stacked, the bottom one focused (Alex's picture): the same.
	g_app.splits = {}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(10)
	testing.expect(t, split_open_draft(&g_app, .Column), "⇧⌘D")
	testing.expect(t, split_open_draft(&g_app, .Column), "⇧⌘D again")
	sc_settle(20)
	si := split_active_index(&g_app)
	split_pane_close(&g_app, si, 0)
	sc_settle(20)
	testing.expect_value(t, sb_panes(), "+[+]")
	top := g_app.splits[si].draft_serial[0]
	testing.expect(t, sb_btn(0).w > 0 && sb_btn(1).w > 0, "both new-session panes have a button")
	sb_click(sb_btn(0))
	testing.expect_value(t, sb_panes(), "[+]+")
	testing.expect(t, sb_menu_open(), "menu")
	sb_choose(.Unsplit_Pane)
	if si2, _ := split_find_draft(&g_app, top); si2 >= 0 do testing.expect(t, false, "the top new-session pane is the one removed")

	// No split: no pane buttons, and the window's corner is not a button.
	g_app.splits = {}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(10)
	testing.expect_value(t, g_app.split_vis.pane_btn_r, [MAX_SPLIT_PANES]Rect{})
	lay := compute_shell_layout(1100, 760, g_app.sidebar_side, g_app.sidebar_width, g_app.sidebar_open ? 1 : 0)
	cy := toolbar_row_center_y()
	corner := toolbar_split_btn_rect(lay.sheet_r, 1100, Rect{lay.sheet_r.x + lay.sheet_hdr_x, cy - 14, 28, 28}, cy)
	sb_click(corner)
	testing.expect(t, !sb_menu_open(), "no split menu without a split")
	sc_key(.Escape)
	sc_settle(5)

	if len(g_sc.png) == 0 do return

	// Stills: stacked and side by side, dark and light; at rest, the unfocused pane's button under the
	// pointer, and its menu.
	GRID :: `{"d":"row","r":0.5,"a":{"d":"col","r":0.5,"a":{"p":0},"b":{"p":1}},"b":{"d":"col","r":0.5,"a":{"p":2},"b":{"p":3}}}`
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		mode := dark ? "dark" : "light"
		for c in ([2]struct{name, tree: string, other: int}{{"stacked", COL, 0}, {"side", ROW, 0}}) {
			sb_layout(c.tree, 1, "s-a", "s-b")
			sb_away()
			sc_shot(fmt.tprintf("%s-%s-rest", c.name, mode))
			sb_hover(sb_btn(c.other))
			sc_shot(fmt.tprintf("%s-%s-hover-unfocused", c.name, mode))
			sb_click(sb_btn(c.other))
			sc_settle(20)
			sc_shot(fmt.tprintf("%s-%s-menu", c.name, mode))
			sc_key(.Escape)
			sc_settle(10)
		}
		sb_layout(GRID, 3, "s-a", "s-b", "s-c", "s-d")
		sb_away()
		sc_shot(fmt.tprintf("grid-%s-rest", mode))
	}
	g_app.dark_mode = true
	// Alex's picture: two new-session panes, stacked, the bottom one focused.
	g_app.splits = {}
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(10)
	_ = split_open_draft(&g_app, .Column)
	_ = split_open_draft(&g_app, .Column)
	split_pane_close(&g_app, split_active_index(&g_app), 0)
	sc_settle(40)
	sb_away()
	sc_shot("drafts-dark-rest")
	sb_hover(sb_btn(0))
	sc_shot("drafts-dark-hover-unfocused")
}
