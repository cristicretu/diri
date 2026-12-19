package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The scenes of bench_hotpath.odin, held to counts that do not depend on the machine: scratch bytes,
// quads handed to the draw list, and answers equal to those of the plain scans they replaced.

@(private = "file")
hot_test_begin :: proc(t: ^testing.T) -> (home: string, ok: bool) {
	home = fmt.aprintf("%s/../build/test-homes/hotpath-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	g_marks_still, g_marks_still_fixed = true, true
	return home, testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
}

@(private = "file")
hot_test_end :: proc(home: string) {
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	sbsel_clear(&g_app)
	g_marks_still, g_marks_still_fixed = false, false
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	field_clear(&g_app.cmd_field)
	g_app.splits = {}
	chat_height_cache_destroy(&g_app.chat_h_cache)
	g_app.chat_h_cache = {}
	wl_remove_tree(home)
	delete(home)
}

@(test)
test_hot_closed_palette_costs_the_same_with_more_sessions :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	temp: [2]int
	for n, i in ([2]int{40, 400}) {
		hot_open(n, 8, 2, 1280)
		hot_search(1280, "zebra") // typed, then closed: the words stay in the field
		testing.expect(t, !behavior_is_open(&g_app.beh, ID_CMD_MENU) && field_str(&g_app.cmd_field) == "zebra", "closed with its text")
		temp[i] = hot_frame(1280).temp
	}
	testing.expectf(t, temp[0] > 0 && temp[1] - temp[0] < 1024, "a still frame's scratch memory grew with the sessions: %d -> %d bytes", temp[0], temp[1])

	// A page of the palette ends with it.
	k := [1]Event{{kind = .Key_Down, key = .K, mods = MOD_CMD}}
	_ = hot_frame(1280, k[:])
	agents_page_enter(&g_app)
	_ = hot_frame(1280)
	testing.expect(t, agents_page_active(&g_app), "on the agents page")
	behavior_dismiss_top(&g_app.beh)
	_ = hot_frame(1280)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	testing.expect(t, !agents_page_active(&g_app), "the next palette starts at its first page")
}

@(test)
test_hot_overlays_have_their_place_when_they_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	hot_open(12, 3, 2, 1280)

	// Settings opened, and its close button pressed, in one batch of input.
	close := compute_settings_geom(&g_app, 1280, HOT_H).close_r
	x, y := close.x + close.w * 0.5, close.y + close.h * 0.5
	open := [1]Event{{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}
	_ = hot_frame(1280, open[:])
	testing.expect(t, behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG), "⌘, opens Settings")
	top, _ := behavior_top_overlay(&g_app.beh)
	testing.expect_value(t, top.bounds, compute_settings_geom(&g_app, 1280, HOT_H).dlg_r)
	esc := [1]Event{{kind = .Key_Down, key = .Escape}}
	_ = hot_frame(1280, esc[:])
	hot_settle(1280)
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG), "Esc closes it")
	both := [3]Event{{kind = .Key_Down, key = .Comma, mods = MOD_CMD}, {kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y}}
	_ = hot_frame(1280, both[:])
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG), "opened and closed in one batch")
	hot_settle(1280)

	// The model picker: its place is worked out as it opens, and kept while it fades out.
	calm := hot_frame(1280).quads
	mb := composer_geom(hot_composer_rect(), g_app.size_tier, 60).model
	click := [2]Event{{kind = .Mouse_Move, x = mb.x + 12, y = mb.y + mb.h * 0.5}, {kind = .Mouse_Down, x = mb.x + 12, y = mb.y + mb.h * 0.5}}
	_ = hot_frame(1280, click[:])
	if !testing.expect(t, behavior_is_open(&g_app.beh, ID_MODE_MENU), "the model button opens the picker") do return
	top, _ = behavior_top_overlay(&g_app.beh)
	testing.expect(t, top.bounds.h > MLN_ROW * 2 && top.bounds.y + top.bounds.h <= HOT_H, "its place is known on that frame")
	hot_settle(1280)
	_ = hot_frame(1280, esc[:])
	fading := hot_frame(1280).quads
	testing.expectf(t, model_line_showing() && fading > calm + 10, "still drawn while it fades (%d quads, %d without it)", fading, calm)
	hot_settle(1280)
	testing.expect(t, !model_line_showing(), "then gone")
}

@(private = "file")
hot_composer_rect :: proc() -> Rect {
	lay := compute_shell_layout(1280, HOT_H, g_app.sidebar_side, g_app.sidebar_width, 1, -1)
	x, w, _ := chat_column_rect(lay.sheet_r, false)
	h := composer_desired_height(&g_app.composer_field, w, false, 0)
	return Rect{x, lay.sheet_r.y + lay.sheet_r.h - h - 18, w, h}
}

// A narrower window lays a long chat out again (chat_place): what is off screen is measured, not drawn.
@(test)
test_hot_chat_resize_measures_what_is_off_screen :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	hot_open(6, 2, 120, 820)
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-long")]
	for &m, i in th.messages {
		switch i % 12 {
		case 0: append(&m.attachments, strings.clone("/tmp/hot/invoice.pdf"))
		case 1, 7: for s in ([?]string{"Read src/invoices.ts", "Ran npm test", "Edited src/ledger.ts"}) do append(&m.steps, strings.clone(s))
		case 2:
			long := strings.repeat("Compare every line with the ledger, then the tax.\n", 40)
			delete(m.text)
			m.text = long
		case 5:
			delete(m.text)
			m.text = strings.clone("راجع الفاتورة التالية وقارنها مع دفتر الأستاذ قبل أن تغير أي شيء في هذا الملف.")
		}
	}
	hot_settle(820)
	for _ in 0 ..< 20 do _ = hot_frame(820)
	entries := &g_app.chat_h_cache.entries
	for _, i in entries do testing.expectf(t, entries[i].key != 0, "message %d is laid out", i)

	key := entries[3].key
	first := hot_frame(760)
	testing.expect(t, entries[3].key != key, "measured again at the new width")
	for _ in 0 ..< 20 do _ = hot_frame(760)
	still := hot_frame(760)
	testing.expectf(t, first.pushed - int(first.quads) < 40, "the resize frame built quads for what is off screen: %d built, %d sent (at rest %d, %d)", first.pushed, first.quads, still.pushed, still.quads)

}

@(test)
test_hot_note_resize_measures_what_is_off_screen :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	ed := new(Note_Editor_State)
	defer {
		note_doc_destroy(&ed.doc) // not note_editor_destroy, which saves
		free(ed)
	}
	hot_note_make(ed, 300)
	_ = hot_note_draw(ed, 700)
	ed.scroll.offset = ed.scroll.content_h - HOT_H - 60
	_ = hot_note_draw(ed, 700)
	first := hot_note_draw(ed, 600)
	at_resize := make([]Rect, 300)
	defer delete(at_resize)
	for i in 0 ..< 300 do at_resize[i] = ed.geom[i].block
	still := hot_note_draw(ed, 600)
	testing.expect_value(t, first.quads, still.quads)
	testing.expectf(t, first.pushed < still.pushed + still.pushed / 10, "the resize frame drew the blocks above: %d quads, %d at rest", first.pushed, still.pushed)
	for i in 0 ..< 300 do testing.expect_value(t, ed.geom[i].block, at_resize[i])
}

@(test)
test_hot_canvas_marks_are_the_selection :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	canvas_spots_clear()
	hot_open(100, 9, 2, 1280)
	canvas_request(.All)
	hot_settle(1280)
	defer {
		canvas_close()
		canvas_spots_clear()
	}
	agree :: proc(t: ^testing.T, when_: string, want: int) {
		n := 0
		for i in 0 ..< g_canvas.n {
			on := canvas_tile_selected(&g_app, i)
			if on do n += 1
			testing.expectf(t, canvas_tile_marked(&g_app, i) == on, "%s: tile %d", when_, i)
		}
		testing.expectf(t, n == want && canvas_sel_count(&g_app) == want, "%s: %d selected, %d counted, want %d", when_, n, canvas_sel_count(&g_app), want)
	}
	testing.expect_value(t, g_canvas.n, 100)
	agree(t, "nothing selected", 0)
	canvas_select_all(&g_app)
	agree(t, "all", 100)
	for i in 0 ..< 100 do if i % 3 == 0 do canvas_select_tile(&g_app, i, false)
	agree(t, "a third let go", 66)
	// The list comes back in another order: the marks follow the sessions, not their rows.
	st := &g_app.client.state
	st.threads[0], st.threads[60] = st.threads[60], st.threads[0]
	st.threads[5], st.threads[41] = st.threads[41], st.threads[5]
	sync_app_from_daemon(&g_app)
	_ = hot_frame(1280)
	agree(t, "after the list moved", 66)
	sbsel_clear(&g_app)
	agree(t, "cleared", 0)
}

@(test)
test_hot_sync_keeps_each_row_its_own_state :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	hot_open(60, 7, 2, 1280)
	for &a, i in g_app.agents[:60] do if i != g_app.active_agent do a.saved_scroll_offset, a.has_saved_scroll = f32(i) + 0.5, true
	want := make(map[string]f32, 64, context.temp_allocator)
	for &a, i in g_app.agents[:60] do if i != g_app.active_agent do want[strings.clone(agent_id(&a), context.temp_allocator)] = a.saved_scroll_offset
	for &g, i in g_app.groups[:7] do g.collapsed = i % 2 == 0
	// Projects renamed, one moved away, two swapped; sessions in another order.
	st := &g_app.client.state
	delete(st.groups[2].name)
	st.groups[2].name = strings.clone("renamed") // known by its folder
	delete(st.groups[4].path)
	st.groups[4].path = strings.clone("/tmp/hot/moved") // known by its name
	st.groups[0], st.groups[1] = st.groups[1], st.groups[0]
	for i in 0 ..< 30 do st.threads[i], st.threads[59 - i] = st.threads[59 - i], st.threads[i]
	sync_app_from_daemon(&g_app)
	for &a in g_app.agents[:60] do if off, had := want[agent_id(&a)]; had do testing.expect_value(t, a.saved_scroll_offset, off)
	for closed, i in ([7]bool{false, true, true, false, true, false, true}) do testing.expectf(t, g_app.groups[i].collapsed == closed, "project %d folded: %v", i, g_app.groups[i].collapsed)

	// Tokens find their reply wherever the list puts it.
	_, _ = hot_stream(64)
	at := store_find_thread(st, "t-stream")
	st.threads[at], st.threads[33] = st.threads[33], st.threads[at]
	_, _ = hot_stream(64)
	testing.expect_value(t, len(st.threads[33].messages[1].text) >= 128, true)
	resize(&st.threads, 30) // and it is gone
	testing.expect(t, !daemon_client_apply_line(&g_app.client, `{"ev":"delta","thread_id":"t-stream","msg_idx":1,"text":"x"}`), "a token for a closed session is dropped")
	resize(&st.threads, 60)
}

@(test)
test_hot_rules_group_as_a_scan_would :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for n in ([?]int{0, 1, 7, 240}) {
		rules := make([]Approval_Rule, n, context.temp_allocator)
		for &r, i in rules do r.project = fmt.tprintf("/p/%d", (i * 7 + i / 5) % 11)
		plain := make([dynamic]int, 0, n, context.temp_allocator)
		for r, i in rules {
			seen := false
			for j in plain do if rules[j].project == r.project do seen = true
			if !seen do for k in i ..< n do if rules[k].project == r.project do append(&plain, k)
		}
		got := perm_rules_by_project(rules)
		testing.expect_value(t, len(got), n)
		for k, i in plain do testing.expect_value(t, got[i], k)
	}
}

// In a narrow window the chat widens along with the sidebar, instead of all at once after it. What is out
// of view is laid out once, when it has stopped.
@(test)
test_hot_chat_follows_the_sidebar :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home, ok := hot_test_begin(t)
	defer hot_test_end(home)
	if !ok do return
	for W in ([]f32{640, 760}) {
		hot_open(6, 2, 200, W)
		for _ in 0 ..< 40 do _ = hot_frame(W)
		entries := &g_app.chat_h_cache.entries
		for open in ([]bool{false, true}) {
			g_app.sidebar_open = open
			g_app.sidebar_open_sp.target = open ? 1 : 0
			first := entries[0].w
			inset, relaid := g_app.reply_inset, 0
			lane := compute_shell_layout(W, HOT_H, g_app.sidebar_side, g_app.sidebar_width, open ? 0 : 1, g_app.sidebar_side_sp.value).sheet_r.w
			for f in 0 ..< 60 {
				was := entries[0].w
				_ = hot_frame(W)
				lay := compute_shell_layout(W, HOT_H, g_app.sidebar_side, g_app.sidebar_width, g_app.sidebar_open_sp.value, g_app.sidebar_side_sp.value)
				_, w, _ := chat_column_rect(lay.sheet_r, false)
				testing.expectf(t, abs(entries[len(entries) - 1].w - w) < 0.01, "%v open=%v frame %d: the chat is %.1f wide, its column %.1f", W, open, f, entries[len(entries) - 1].w, w)
				// The indent comes in no faster than the margin closes, however far the sidebar went in this frame.
				most := abs(lay.sheet_r.w - lane) * 0.5 * REPLY_INSET / (REPLY_GUTTER_FIT - CHAT_COL_MARGIN)
				testing.expectf(t, abs(g_app.reply_inset - inset) <= most + 0.1, "%v open=%v frame %d: replies jump from %.1f to %.1f", W, open, f, inset, g_app.reply_inset)
				inset, lane = g_app.reply_inset, lay.sheet_r.w
				if entries[0].w != was do relaid += 1
			}
			testing.expect_value(t, g_app.sidebar_open_sp.value, g_app.sidebar_open_sp.target)
			testing.expect_value(t, relaid, 1)
			testing.expect(t, entries[0].w != first)
			for e, i in entries do testing.expectf(t, e.w == entries[0].w, "message %d is laid out at the end", i)
			testing.expect(t, abs(g_app.chat_scroll.offset + g_app.last_chat_vp_h - g_app.chat_scroll.content_h) < 1, "still at the end of the chat")
		}
	}
}
