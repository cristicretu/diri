package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// What is under a still pointer when the content moves, through the real app_frame (headless Metal): the
// wheel over a list, the wheel over a chat, and a wheel and a click in one frame.
// DIRI_FRAME_HITS_PNG=<dir> also writes the frames, with where the pointer was and its shape in
// frames.txt.

@(private = "file")
fh_log: strings.Builder

@(private = "file")
fh_shot :: proc(name: string, x, y: f32) {
	if len(g_sc.png) == 0 do return
	sc_shot(name)
	fmt.sbprintf(&fh_log, "%s %.1f %.1f %d\n", name, x, y, i32(g_cursor_now))
}

@(private = "file")
fh_state :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":240.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"fh-0"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	now := diri_now_unix()
	asks := [6]string{"How do I run one test?", "And the slow ones?", "How do I see what it read?", "Can I profile it?", "Where does the cache live?", "How do I ship it?"}
	cmds := [6]string{"make test ONLY=last_row", "make test SLOW=1", "parser --trace sample.md", "make profile && open profile.svg", "parser --clear-cache", "make release VERSION=0.8.0"}
	says := [6]string{"Name it after ONLY, as it is written in the test file.", "They are off by default, because the large files take a minute.", "It prints one line for each block it opens and closes.", "The time goes to closing blocks, so look there first.", "It is rebuilt on the next run, so it is safe to clear.", "That builds it, signs it and writes the notes."}
	for ti in 0 ..< 2 {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"fh-%d","group_idx":0,"title":"%s","cwd":"%s/parser","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, ti, ti == 0 ? "Parser commands" : "Release notes", home, now - i64(ti) * 60)
		for k in 0 ..< 12 {
			if k > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"%s","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"%s\n\n`, asks[k % 6], says[k % 6])
			fmt.sbprintf(&b, "```sh\\n%s\\n```", cmds[k % 6])
			fmt.sbprintf(&b, `\n\nMore in [the guide](https://example.com/guide/%d).","steps":[]}}`, k)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// The Copy button nearest `y`, at least `far` away from it, drawn in full.
@(private = "file")
fh_copy :: proc(y, far: f32, above := false) -> (hit: Words_Copy_Hit, ok: bool) {
	wi := &g_app.words_wi
	best := max(f32)
	for c in wi.copies[:wi.copy_count] {
		d := above ? y - (c.r.y + c.r.h * 0.5) : c.r.y + c.r.h * 0.5 - y
		if d < far || d >= best || c.r.h < 23 do continue
		best, hit, ok = d, c, true
	}
	return
}

@(test)
test_hits_follow_what_moves_under_the_pointer :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/frame-hits-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	diri_os_clipboard_use_private(true)
	g_sc.png = os.get_env("DIRI_FRAME_HITS_PNG", context.allocator)
	fh_log = strings.builder_make()
	defer {
		if len(g_sc.png) > 0 do _ = os.write_entire_file(fmt.tprintf("%s/frames.txt", g_sc.png), fh_log.buf[:])
		strings.builder_destroy(&fh_log)
		delete(g_sc.png)
		g_sc.png = ""
		diri_os_clipboard_use_private(false)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.beh.overlay_count = 0
		g_copied_block = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none() // acp_catalog.odin
	defer acp_test_unlock_dirs()

	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)fh_state(home)) == nil) do return
	store_state_destroy(&g_app.client.state)
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "fh-0"))
	sc_settle(40)

	// 1. A chat scrolls under a still pointer: the frame that moves a Copy button there shows the hand.
	scroll := chat_active_scroll(&g_app)
	if !testing.expect(t, scroll.offset > 400, "the chat is long and read at its end") do return
	scroll.offset -= 300
	g_app.chat_follow.mode = Chat_Read{}
	sc_settle(10)
	at, ok := fh_copy(SC_TEST_H * 0.3, 0)
	if !testing.expect(t, ok, "a Copy button is on screen") do return
	x := at.r.x + at.r.w * 0.5
	btn := at.r.y + at.r.h * 0.5
	y := btn + 60 // the wheel brings the button down to the pointer
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(4)
	testing.expect(t, g_cursor_now != .Pointer, "nothing to press yet")
	fh_shot("chat-0", x, y)
	for i in 1 ..= 5 {
		sc_frame(Event{kind = .Scroll, x = x, y = y, dy = 12})
		fh_shot(fmt.tprintf("chat-%d", i), x, y)
	}
	got, _ := fh_copy(y - 14, 0)
	testing.expectf(t, rect_contains(got.r, x, y), "the button came to the pointer (%v, pointer at %.0f)", got.r, y)
	testing.expect_value(t, g_cursor_now, Cursor_Kind.Pointer)
	sc_frame(Event{kind = .Scroll, x = x, y = y, dy = 40})
	testing.expect(t, g_cursor_now != .Pointer, "and goes as soon as it has passed")

	// 2. The wheel and the click land in one frame: the click is for what the wheel brought there.
	sc_settle(4)
	next, ok2 := fh_copy(SC_TEST_H * 0.45, 0, above = true)
	if !testing.expect(t, ok2, "a Copy button above the middle") do return
	want := strings.clone(next.text, context.allocator)
	defer delete(want)
	x = next.r.x + next.r.w * 0.5
	y = next.r.y + next.r.h * 0.5 + 72
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(4)
	diri_os_clipboard_set(raw_data(string("nothing copied")), 14)
	fh_shot("click-0", x, y)
	g_copied_block = {}
	sc_frame(Event{kind = .Scroll, x = x, y = y, dy = 72}, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, Event{kind = .Mouse_Up, x = x, y = y})
	sc_frame()
	fh_shot("click-1", x, y)
	buf: [256]u8
	n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
	testing.expect_value(t, string(buf[:max(0, n)]), want)

	// 3. The model list: the row that came under the pointer is the one highlighted.
	g_app.beh.overlay_count = 0
	cat := model_catalog_slice()
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(cat)), roving_index = i32(model_row_by_id(model_selected_id()))})
	model_picker_open_reset(&g_app)
	sc_settle()
	top, _ := behavior_top_overlay(&g_app.beh)
	list_y := top.bounds.y + PICKER_PAD + PICKER_SEARCH_H + PICKER_PAD
	x, y = top.bounds.x + 120, list_y + PICKER_ROW * 5.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(4)
	fh_shot("models-0", x, y)
	was := g_picker.scroll
	for i in 1 ..= 6 {
		sc_frame(Event{kind = .Scroll, x = x, y = y, dy = -PICKER_ROW * 0.5})
		fh_shot(fmt.tprintf("models-%d", i), x, y)
	}
	testing.expectf(t, g_picker.scroll > was, "the list scrolled (%.0f of it)", g_picker.scroll - was)
	if rows := picker_kinds_test(cat); testing.expect(t, g_picker.at >= 0 && g_picker.at < len(rows)) {
		ry := list_y + rows[g_picker.at].y - g_picker.scroll
		testing.expectf(t, y >= ry && y < ry + PICKER_ROW, "the highlighted row is at %.0f, the pointer at %.0f", ry, y)
	}

	// 4. ⌘K: the same, and Enter runs the row under the pointer.
	g_app.beh.overlay_count = 0
	sc_settle(10)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	field_clear(&g_app.cmd_field)
	sc_settle()
	cmd, has_cmd := behavior_top_overlay(&g_app.beh)
	if !testing.expect(t, has_cmd && g_cmd_layout.count > 8, "enough commands to scroll") do return
	first := cmd_row_rect(fh_cmd_rect(), 0)
	x, y = first.x + first.w * 0.5, first.y + first.h * 0.5 + 5 * CMD_ROW_H
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_settle(4)
	fh_shot("cmd-0", x, y)
	for i in 1 ..= 6 {
		sc_frame(Event{kind = .Scroll, x = x, y = y, dy = -CMD_ROW_H * 0.5})
		fh_shot(fmt.tprintf("cmd-%d", i), x, y)
	}
	cmd, _ = behavior_top_overlay(&g_app.beh)
	testing.expect(t, g_cmd_layout.scroll > 0, "the list scrolled")
	r := cmd_row_rect(fh_cmd_rect(), int(cmd.roving_index))
	testing.expectf(t, rect_contains(r, x, y), "row %d at %.0f, the pointer at %.0f", cmd.roving_index, r.y, y)
	g_app.beh.overlay_count = 0

	// 5. Only the chat moved with its scroll: what floats over it is pressed where it is.
	vp := Rect{300, 60, 700, 600}
	now := chat_active_scroll(&g_app).offset
	testing.expect_value(t, drawn_chat_y(&g_app, vp, now - 40, 400, 200), 240)
	testing.expect_value(t, drawn_chat_y(&g_app, vp, now - 40, 400, 700), 700) // below the chat
	now_sa := chat_active_scroll(&g_app)
	now_sa.over = 25 // stretched past an end, the text is drawn that much further
	testing.expect_value(t, drawn_chat_y(&g_app, vp, now - 40, 400, 200), 265)
	now_sa.over = 0
	saved_open, saved_peek, saved_r := g_app.sidebar_open, g_app.sidebar_peeking, g_layers.peek_r
	g_app.sidebar_open, g_app.sidebar_peeking, g_layers.peek_r = false, true, Rect{0, 0, 500, 760}
	testing.expect_value(t, drawn_chat_y(&g_app, vp, now - 40, 400, 200), 200) // on the peeking sidebar
	testing.expect_value(t, drawn_chat_y(&g_app, vp, now - 40, 600, 200), 240) // beside it
	g_app.sidebar_open, g_app.sidebar_peeking, g_layers.peek_r = saved_open, saved_peek, saved_r
}

@(private = "file")
SC_TEST_H :: f32(760)
@(private = "file")
fh_cmd_rect :: proc() -> Rect {
	b, _ := behavior_top_overlay(&g_app.beh)
	return b.bounds
}

// Buttons go with what drew them: another session, split or window size forgets the last frame's.
@(test)
test_drawn_hits_are_forgotten_with_what_drew_them :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	app := new(App_State)
	defer free(app)
	app.agent_count = 2
	for id, i in ([2]string{"chat", "shell"}) {
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
	}
	here := Rect{10, 10, 100, 24}
	draw :: proc(app: ^App_State, here: Rect) {
		app.active_agent = 0
		drawn_hits_begin(app, -1, 1280, 800)
		g_limit_switch_r = here
		g_ae_ui.todo_toggle_r = here
		g_sub_dock.summary_r = here
		app.composer_voice_hit = {}
		app.browser_tb_geom = {}
		app.reply_hit_count = 2
	}
	left :: proc(app: ^App_State) -> bool {
		return g_limit_switch_r.w > 0 || g_ae_ui.todo_toggle_r.w > 0 || g_sub_dock.summary_r.w > 0 || app.reply_hit_count > 0
	}
	draw(app, here)
	drawn_hits_check(app, -1, 1280, 800)
	testing.expect(t, g_limit_switch_r == here && app.reply_hit_count == 2, "the same view keeps them")
	app.active_agent = 1
	drawn_hits_check(app, -1, 1280, 800)
	testing.expect(t, !left(app), "another session")
	draw(app, here)
	drawn_hits_check(app, -1, 1400, 800)
	testing.expect(t, !left(app), "another window size")
	draw(app, here)
	drawn_hits_check(app, 0, 1280, 800)
	testing.expect(t, !left(app), "a split")
	draw(app, here)
	drawn_hits_begin(app, -1, 1280, 800)
	testing.expect(t, !left(app), "the next frame starts with none")
}
