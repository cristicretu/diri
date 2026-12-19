package diri

import "core:strings"
import "core:testing"

@(private = "file")
test_app :: proc(n: int) -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.group_count = 1
	app.groups[0] = Sidebar_Group{name_len = 4, path_len = 5}
	copy(app.groups[0].name_buf[:], "diri")
	copy(app.groups[0].path_buf[:], "/repo")
	app.agent_count = n
	for i in 0 ..< n {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'
		app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true // never read the user's ~/.diri-odin/notes from tests
	app.active_agent = 0
	app.split_vis.resizing_div = -1
	return app
}

@(private = "file")
pane_rect :: proc(app: ^App_State, si, agent: int) -> Rect {
	sp := &app.splits[si]
	for pi in 0 ..< sp.pane_count {
		if sp.panes[pi] == agent do return app.split_vis.pane_rects[pi]
	}
	return {}
}

@(test)
test_split_tree_insert_remove_ratio :: proc(t: ^testing.T) {
	sp := Split_Tab{active = true, pane_count = 2}
	split_reset_weights(&sp) // legacy flat pair -> Row(p0, p1)
	testing.expect(t, split_tree_valid(&sp))
	testing.expect_value(t, sp.nodes[0].dir, Split_Dir.Row)

	// Split pane 1 below: Row(p0, Column(p1, p2)).
	sp.panes[2] = 7
	testing.expect(t, split_tree_insert(&sp, 1, 2, .Column))
	sp.pane_count = 3
	testing.expect(t, split_tree_valid(&sp))
	vis: Split_Visual_State
	sheet := Rect{0, 0, 800, 600}
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.pane_rects[0], Rect{0, 0, 400, 600})
	testing.expect_value(t, vis.pane_rects[1], Rect{400, 0, 400, 300})
	testing.expect_value(t, vis.pane_rects[2], Rect{400, 300, 400, 300})
	testing.expect(t, !vis.seam_col[0] && vis.seam_col[1], "divider 0 is vertical, divider 1 horizontal")
	testing.expect_value(t, vis.seam_line[1], Rect{400, 300, 400, 1})

	// Drag the horizontal divider to 2/3 (1:1 with the pointer); the vertical one follows x only.
	split_resize_divider(&sp, sheet, 1, 0, 400)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.pane_rects[1].h, f32(400))
	split_resize_divider(&sp, sheet, 0, 560, 10)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.pane_rects[0].w, f32(560))
	testing.expect_value(t, vis.pane_rects[1].h, f32(400))
	// Clamped so no pane collapses.
	split_resize_divider(&sp, sheet, 1, 0, 2)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect(t, vis.pane_folded[1] && vis.pane_rects[1].h == SPLIT_FOLD_H, "pushed past its least height a pane keeps its title")

	// Equal reset: the column side spans one slot along the row, so the row splits 50/50.
	split_reset_weights(&sp)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.pane_rects[0].w, f32(400))
	testing.expect_value(t, vis.pane_rects[1].h, f32(300))

	// Remove the top-right pane: its sibling takes the whole right column, later panes renumber.
	split_drop_pane(&sp, 1, nil)
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect(t, split_tree_valid(&sp))
	testing.expect_value(t, sp.panes[1], 7)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect_value(t, vis.pane_rects[1], Rect{400, 0, 400, 600})

	// Wrapping the root on the left keeps panes in visual order after canonicalize.
	sp.panes[2] = 9
	testing.expect(t, split_tree_wrap_root(&sp, 2, .Row, true))
	sp.pane_count = 3
	split_tree_canonicalize(&sp, nil)
	testing.expect_value(t, sp.panes[0], 9)
	split_compute_pane_layout(&sp, &vis, sheet, 36, 96)
	testing.expect(t, vis.pane_rects[0].x == 0 && abs(vis.pane_rects[0].w - 800.0 / 3.0) < 1, "new left pane takes one third")
}

@(test)
test_split_cmd_d_draft_panes :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	app := test_app(3)
	defer free(app)

	// ⌘D from a single session: [s0 | new session], focus in the new pane (⌘T state).
	testing.expect(t, split_open_draft(app, .Row))
	si := split_active_index(app)
	testing.expect(t, si >= 0, "split shown while the draft is focused")
	sp := &app.splits[si]
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect_value(t, app.active_agent, -1)
	testing.expect(t, split_is_draft(sp, 1) && sp.focused == 1)
	testing.expect_value(t, app.new_chat_group, 0)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)

	// ⇧⌘D in the draft: Row(s0, Column(draft, draft)).
	testing.expect(t, split_open_draft(app, .Column))
	testing.expect_value(t, sp.pane_count, 3)
	testing.expect_value(t, sp.focused, 2)
	testing.expect_value(t, sp.nodes[0].dir, Split_Dir.Row)
	sheet := Rect{0, 0, 900, 700}
	split_compute_pane_layout(sp, &app.split_vis, sheet, 36, 96)
	testing.expect(t, app.split_vis.pane_rects[2].y > 300 && app.split_vis.pane_rects[2].x >= 450, "new pane below the right pane")

	// A send from the focused draft claims that pane for the new thread.
	split_draft_note_submit(app)
	testing.expect(t, app.split_draft_pending != 0)
	testing.expect(t, split_draft_claim(app, 2))
	testing.expect_value(t, app.active_agent, 2)
	testing.expect_value(t, sp.panes[2], 2)
	testing.expect_value(t, split_pane_id(sp, 2), "t2")
	testing.expect(t, split_is_draft(sp, 1), "the other draft stays")

	// Clicking the remaining draft focuses it; ⌘W closes it and its space goes to its sibling.
	focus_split_pane(app, si, 1)
	testing.expect_value(t, app.active_agent, -1)
	testing.expect(t, split_close_focused_draft(app))
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect(t, !split_is_draft(sp, 0) && !split_is_draft(sp, 1))
	split_compute_pane_layout(sp, &app.split_vis, sheet, 36, 96)
	testing.expect_value(t, app.split_vis.pane_rects[1].h, f32(700))

	// Existing drag-to-split still extends the same tree.
	select_agent(app, 0)
	testing.expect(t, split_put(app, 1, app.active_agent, .Left, true))
	testing.expect_value(t, sp.pane_count, 3)
	testing.expect_value(t, sp.panes[0], 1)
	testing.expect(t, split_tree_valid(sp))
}

@(test)
test_layout_encode_decode_round_trip :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	a := test_app(4)
	defer free(a)
	testing.expect(t, split_open_draft(a, .Row))   // [t0 | draft]
	testing.expect(t, split_open_draft(a, .Column)) // [t0 | draft / draft]
	si := split_active_index(a)
	sp := &a.splits[si]
	testing.expect(t, split_draft_fill(a, sp.draft_serial[1], 3)) // top-right holds t3
	split_resize_divider(sp, Rect{0, 0, 1000, 800}, 0, 620, 0)
	split_resize_divider(sp, Rect{0, 0, 1000, 800}, 1, 0, 300)
	focus_split_pane(a, si, 2) // the remaining draft is focused (⌘T state in the pane)
	a.agents[3].saved_scroll_offset = 240
	a.agents[3].has_saved_scroll = true // read earlier messages before quitting
	a.sidebar_open = false

	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(a, &sb)
	data := sb.buf[:]

	b := test_app(4)
	defer free(b)
	b.sidebar_open = true
	layout_restore_from_bytes(b, data)
	bsi := split_active_index(b)
	testing.expect(t, bsi >= 0, "restored split is shown")
	bp := &b.splits[bsi]
	testing.expect_value(t, bp.pane_count, 3)
	testing.expect_value(t, bp.node_count, sp.node_count)
	for i in 0 ..< sp.node_count {
		testing.expect_value(t, bp.nodes[i].dir, sp.nodes[i].dir)
		testing.expect_value(t, bp.nodes[i].pane, sp.nodes[i].pane)
		testing.expect(t, abs(bp.nodes[i].ratio - sp.nodes[i].ratio) < 0.001, "ratio kept")
	}
	testing.expect_value(t, split_pane_id(bp, 0), "t0")
	testing.expect_value(t, split_pane_id(bp, 1), "t3")
	testing.expect(t, split_is_draft(bp, 2) && bp.draft_group[2] == 0, "draft keeps its project")
	testing.expect_value(t, bp.focused, 2)
	testing.expect_value(t, b.active_agent, -1)
	testing.expect(t, !b.agents[3].has_saved_scroll, "after a relaunch a chat opens at its end")
	testing.expect(t, !b.sidebar_open, "collapsed sidebar restored")

	// Encoding the restored state gives the same bytes (stable format).
	sb2 := strings.builder_make(context.temp_allocator)
	layout_serialize(b, &sb2)
	testing.expect_value(t, strings.to_string(sb2), strings.to_string(sb))
}

@(test)
test_layout_restore_missing_sessions :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	app := test_app(3)
	defer free(app)
	doc := `{"version":1,"splits":[
		{"focused":1,"panes":[{"k":"chat","id":"gone"},{"k":"chat","id":"t1"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}},
		{"focused":0,"panes":[{"k":"chat","id":"t0"},{"k":"chat","id":"gone2"},{"k":"draft","project":"/repo"}],
		 "tree":{"d":"row","r":0.3,"a":{"p":0},"b":{"d":"col","r":0.5,"a":{"p":1},"b":{"p":2}}}},
		{"focused":0,"panes":[{"k":"chat","id":"t2"},{"k":"term","agent":"Shell","cwd":"/repo","project":"/repo","title":"zsh","ts":5}],
		 "tree":{"bogus":1}},
		{"focused":0,"panes":[{"k":"draft","project":"/nope"},{"k":"draft","project":""}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}
	],"active":{"split":1}}`
	layout_restore_from_bytes(app, transmute([]u8)doc)

	live := 0
	for si in 0 ..< MAX_SPLITS do if app.splits[si].active do live += 1
	testing.expect_value(t, live, 2) // pair with a gone session dissolves; drafts-only split dropped

	// Split 1: the gone pane closes, its draft sibling fills the column.
	si := split_active_index(app)
	testing.expect(t, si >= 0)
	sp := &app.splits[si]
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect_value(t, split_pane_id(sp, 0), "t0")
	testing.expect(t, split_is_draft(sp, 1))
	testing.expect(t, split_tree_valid(sp))
	testing.expect(t, abs(sp.nodes[0].ratio - 0.3) < 0.001, "outer ratio kept")
	testing.expect_value(t, app.active_agent, find_agent_idx_by_id(app, "t0"))

	// Split 2: a bad tree falls back to an equal row; the terminal comes back as a lazy record.
	ti := -1
	for i in 0 ..< app.agent_count do if row_kind(&app.agents[i]) == .Terminal do ti = i
	testing.expect(t, ti >= 0, "terminal pane restored")
	tsi, _ := find_split_for_agent(app, ti)
	testing.expect(t, tsi >= 0 && tsi != si)
	testing.expect(t, row_terminal(&app.agents[ti]).slot == nil)
	testing.expect_value(t, row_cwd(&app.agents[ti]), "/repo")
	testing.expect_value(t, app.agents[ti].group, 0)
	testing.expect_value(t, app.splits[tsi].nodes[0].dir, Split_Dir.Row)

	// Garbage never crashes or changes anything.
	before := app.splits
	layout_restore_from_bytes(app, transmute([]u8)string(`{"splits":[{"panes":3}],"active":7}`))
	layout_restore_from_bytes(app, transmute([]u8)string(`not json`))
	testing.expect(t, before == app.splits)
}

@(test)
test_split_put_every_side :: proc(t: ^testing.T) {
	app := test_app(4)
	defer free(app)
	app.active_agent = 0
	// Unsplit: a new split with the session on the right.
	testing.expect(t, split_put(app, 1, 0, .Right))
	si, _ := find_split_for_agent(app, 0)
	testing.expect(t, si >= 0)
	sp := &app.splits[si]
	testing.expect_value(t, sp.pane_count, 2)
	testing.expect_value(t, app.active_agent, 1)

	// Beside one pane: that pane gives half, the other keeps its size and its session.
	testing.expect(t, split_put(app, 2, 0, .Below))
	testing.expect_value(t, sp.pane_count, 3)
	rects: [MAX_SPLIT_NODES]Rect
	split_tree_rects(sp, Rect{0, 0, 800, 600}, &rects)
	at :: proc(app: ^App_State, sp: ^Split_Tab, rects: ^[MAX_SPLIT_NODES]Rect, i: int) -> Rect {
		_, pi := find_split_for_agent(app, i)
		leaf, _ := split_tree_find_leaf(sp, pi)
		return rects[leaf]
	}
	testing.expect_value(t, at(app, sp, &rects, 0), Rect{0, 0, 400, 300})
	testing.expect_value(t, at(app, sp, &rects, 2), Rect{0, 300, 400, 300})
	testing.expect_value(t, at(app, sp, &rects, 1), Rect{400, 0, 400, 600})

	// Along the whole split.
	testing.expect(t, split_put(app, 3, 0, .Above, whole = true))
	split_tree_rects(sp, Rect{0, 0, 800, 600}, &rects)
	testing.expect_value(t, at(app, sp, &rects, 3), Rect{0, 0, 800, 300})

	// Moving a pane inside its split keeps the count.
	testing.expect(t, split_put(app, 3, 1, .Right))
	testing.expect_value(t, sp.pane_count, 4)
	testing.expect_value(t, sp.panes[3], 3)

	testing.expect(t, !split_put(app, 2, 2, .Right), "beside itself")
	testing.expect(t, !split_put(app, 1, -1, .Right), "nothing to split beside")
}
