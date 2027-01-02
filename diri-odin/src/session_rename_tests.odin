package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Renaming, ⌘↑/⌘↓ and middle-click through the real app_frame (headless Metal), on made-up sessions in a
// scratch HOME. DIRI_RENAME_PNG=<dir> also writes the frames. Helpers: sidebar_close_tests.odin.

@(private = "file")
rn_type :: proc(s: string, kind := Event_Kind.Text) {
	ev := Event{kind = kind}
	ev.text_len = i32(copy(ev.text[:], s))
	sc_frame(ev)
	sc_settle(2)
}

@(private = "file")
rn_title :: proc(id: string) -> string {
	return agent_title(&g_app.agents[find_agent_idx_by_id(&g_app, id)], g_app.locale)
}

@(private = "file")
rn_double :: proc(id: string, dx: f32 = 0) {
	x, y := sc_at(id)
	for n in 1 ..= 2 {
		sc_frame(Event{kind = .Mouse_Down, x = x + dx, y = y, key = Key_Code(n)})
		sc_frame(Event{kind = .Mouse_Up, x = x + dx, y = y})
	}
	sc_settle(3)
}

@(test)
test_session_rename_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/rename-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_RENAME_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		g_rename.on = false
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sidebar_side = .Left
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	// 1. ⌘R: the text starts selected, typing replaces it, Return saves, the message box is untouched.
	focus := g_app.beh.focused_id
	sc_key(.R, MOD_CMD)
	testing.expect(t, rename_active())
	testing.expect_value(t, field_selected_text(&g_rename.field), "Fix the login race")
	sc_shot("01-rename")
	rn_type("Login")
	rn_type(" race 修复")
	sc_shot("02-typed")
	sc_key(.Z, MOD_CMD)
	testing.expect_value(t, field_str(&g_rename.field), "Login")
	sc_key(.Z, MOD_CMD | MOD_SHIFT)
	testing.expect_value(t, field_str(&g_rename.field), "Login race 修复")
	sc_key(.Enter)
	testing.expect(t, !rename_active())
	testing.expect_value(t, rn_title("s-a"), "Login race 修复")
	dt := app_store_thread_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	testing.expect(t, dt != nil && dt.named && dt.title == "Login race 修复")
	testing.expect_value(t, g_app.beh.focused_id, focus)
	testing.expect_value(t, g_app.composer_field.len, 0)
	sc_shot("03-saved")

	// 2. Escape puts the name back and goes no further; an input method keeps its own Return.
	sc_click("s-c", MOD_CMD) // a selection Escape would otherwise clear
	sc_key(.R, MOD_CMD)
	rn_type("nope")
	sc_key(.Escape)
	testing.expect_value(t, rn_title("s-a"), "Login race 修复")
	testing.expect_value(t, g_app.sbsel.units, 2)
	sc_key(.Escape)
	sc_key(.R, MOD_CMD)
	rn_type("ni", .IME_Marked)
	sc_key(.Enter)
	testing.expect(t, rename_active(), "still composing")
	sc_key(.Escape)
	testing.expect(t, rename_active(), "still composing")
	rn_type("", .IME_Marked)
	sc_key(.Escape)
	testing.expect(t, !rename_active())

	// 3. Double-click on a name; a word, a drag and the caret inside the field; a click away saves and still
	// does what it was for.
	rn_double("s-b", -20)
	testing.expect_value(t, field_selected_text(&g_rename.field), "Retry on 429")
	fx, fy := g_rename.text_x, g_rename.r.y + 8
	sc_frame(Event{kind = .Mouse_Down, x = fx + 3, y = fy, key = Key_Code(2)})
	testing.expect_value(t, field_selected_text(&g_rename.field), "Retry")
	sc_frame(Event{kind = .Mouse_Up, x = fx + 3, y = fy})
	sc_frame(Event{kind = .Mouse_Down, x = fx - 2, y = fy, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = fx + 300, y = fy})
	testing.expect_value(t, field_selected_text(&g_rename.field), "Retry on 429")
	sc_frame(Event{kind = .Mouse_Up, x = fx + 300, y = fy})
	sc_frame(Event{kind = .Mouse_Down, x = fx + 300 - 260, y = fy, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = fx + 300 - 260, y = fy})
	testing.expect_value(t, field_selected_text(&g_rename.field), "")
	sc_key(.Right, MOD_CMD)
	rn_type("s")
	sc_click("s-e")
	testing.expect(t, !rename_active())
	testing.expect_value(t, rn_title("s-b"), "Retry on 429s")
	testing.expect_value(t, sc_open(), "e")

	// 4. An emptied chat name keeps the title, and lets it be named automatically again.
	sc_click("s-a")
	sc_key(.R, MOD_CMD)
	sc_key(.Backspace)
	sc_shot("04-emptied")
	sc_key(.Enter)
	testing.expect_value(t, rn_title("s-a"), "Login race 修复")
	dt = app_store_thread_for_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	testing.expect(t, dt != nil && !dt.named)

	// 5. ⌘↓ and ⌘↑, with text in the message box, around both ends, out of an unfinished rename.
	_ = field_append_text(&g_app.composer_field, "two words", true)
	sc_key(.Down, MOD_CMD)
	testing.expect_value(t, sc_open(), "b")
	sc_key(.R, MOD_CMD)
	rn_type("Retries")
	sc_key(.Down, MOD_CMD)
	testing.expect_value(t, sc_open(), "c")
	testing.expect_value(t, rn_title("s-b"), "Retries")
	sc_key(.Up, MOD_CMD)
	sc_key(.Up, MOD_CMD)
	testing.expect_value(t, sc_open(), "a")
	sc_key(.Up, MOD_CMD)
	testing.expect(t, g_app.active_agent < 0 && g_app.new_chat_group == space_chat_draft(0))
	sc_key(.Up, MOD_CMD)
	testing.expect_value(t, sc_open(), "h")
	sc_key(.Down, MOD_CMD)
	testing.expect(t, g_app.active_agent < 0 && g_app.new_chat_group == space_chat_draft(0))
	sc_key(.Down, MOD_CMD)
	testing.expect_value(t, sc_open(), "a")

	sched_page_open(&g_app, .List, "") // and back out of Scheduled
	sc_settle(3)
	testing.expect(t, sched_page_active(&g_app))
	sc_key(.Down, MOD_CMD)
	testing.expect(t, !sched_page_active(&g_app))
	testing.expect_value(t, sc_open(), "a")

	// 6. The row menu has room for it, and a hidden sidebar shows itself only for the edit.
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = find_agent_idx_by_id(&g_app, "s-c")}
	execute_ctx_action(&g_app, .Rename_Session)
	sc_settle(3)
	testing.expect_value(t, field_str(&g_rename.field), "Cache the font atlas")
	sc_key(.Escape)
	toggle_sidebar_open(&g_app)
	sc_settle(60)
	sc_shot("05-hidden-before")
	sc_key(.R, MOD_CMD)
	sc_settle(60)
	testing.expect(t, rename_active() && g_app.sidebar_peeking)
	sc_shot("05-hidden-sidebar")
	sc_key(.Enter)
	testing.expect(t, !g_app.sidebar_peeking)
	toggle_sidebar_open(&g_app)
	sc_settle(60)

	// 7. One pane of a split, on the other side, in light.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-d"), g_app.active_agent, .Right, true)
	sc_settle()
	toggle_sidebar_side(&g_app)
	toggle_dark_mode(&g_app)
	sc_settle(60)
	sc_shot("06-split-before")
	_ = rename_start(&g_app, find_agent_idx_by_id(&g_app, "s-d"))
	sc_settle(3)
	sc_shot("06-split")
	rn_type("A much longer name than a sidebar row can ever show at once")
	sc_shot("07-split-long")
	sc_key(.Tab)
	testing.expect_value(t, rn_title("s-d"), "A much longer name than a sidebar row can ever show at once")
	sc_shot("08-split-saved")
	g_app.settings_tab = .Keyboard
	sc_key(.Slash, MOD_CMD)
	sc_settle(60)
	sc_shot("09-shortcuts")
	sc_key(.Escape)
	toggle_dark_mode(&g_app)
}

@(test)
test_daemon_keeps_chosen_title :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone("t1"), title = strings.clone("Auto"), model_id = strings.clone("claude-opus-5-5")})
	th := &d.state.threads[0]
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_flags","thread_id":"t1","title":"Imported"}`)
	testing.expect(t, th.title == "Imported" && !th.named)
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_flags","thread_id":"t1","named":true,"title":"Mine"}`)
	testing.expect(t, th.title == "Mine" && th.named)
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_flags","thread_id":"t1","pinned":true}`)
	testing.expect(t, th.title == "Mine" && th.named && th.pinned)
	daemon_handle_client_line(&d, -1, `{"op":"set_thread_flags","thread_id":"t1","named":false,"title":""}`)
	testing.expect(t, th.title == "Mine" && !th.named)
}

@(test)
test_chosen_name_stays :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator

	// Chats: saved with the thread, and never named again by itself.
	st: Store_State
	th := Store_Thread{id = "t1", title = "Mine", named = true, model_id = "claude-opus-5-5"}
	append(&th.messages, Store_Message{from_user = true, text = "Please fix the login form on the settings page"})
	testing.expect(t, !title_due(&th, true))
	append(&st.threads, th)
	sb := strings.builder_make()
	store_state_write_json(&sb, &st)
	testing.expect(t, strings.contains(strings.to_string(sb), `"named":true`))

	// Terminals: a program or a web address can't take it over, and it goes back when cleared.
	ts := term_session_create(40, 6, true)
	defer term_session_destroy(ts)
	a := Agent_Thread{data = Terminal_Data{}, named = true}
	a.title_len = set_buf(a.title_buf[:], "Deploy box")
	ts.osc_title_len = copy(ts.osc_title_buf[:], "building the parser")
	ts.agent_kind = .Claude
	app := new(App_State)
	term_names_sync_row(app, 0, &a, ts)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Deploy box")
	testing.expect(t, strings.contains(dterm_row_meta(app, &a), `"title":"Deploy box","named":true`))
	d := Dterm{meta = dterm_row_meta(app, &a)}
	d.fam.title = "building the parser"
	testing.expect_value(t, fam_title(&d), "Deploy box")
	a.named = false
	ts.tn.synced = false
	term_names_sync_row(app, 0, &a, ts)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "building the parser")
	d.meta = dterm_row_meta(app, &a)
	testing.expect_value(t, fam_named(&d), "")

	// Hosts.
	recs := []Remote_Record{{sid = "0123456789abcdef", host = "box", agent = .Claude, title = "Mine", named = true}}
	back := remote_parse_sessions(transmute([]u8)remote_sessions_json(recs))
	if len(back) == 1 do testing.expect(t, back[0].named)
}

@(test)
test_term_middle_click :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ts := term_session_create(40, 10, true)
	defer term_session_destroy(ts)
	sink := make([dynamic]u8, context.temp_allocator)
	ts.reply_sink = &sink
	vp := Rect{0, 0, 600, 400}
	ev := Event{kind = .Middle_Click, x = 40, y = 40}
	testing.expect(t, !term_middle_click(ts, vp, ev), "nothing asked for the mouse, no link")
	testing.expect_value(t, len(sink), 0)
	ts.mouse_tracking = .Button_Events
	ts.mouse_sgr = true
	testing.expect(t, term_middle_click(ts, vp, ev))
	s := string(sink[:])
	testing.expect(t, strings.has_prefix(s, "\x1b[<1;") && strings.has_suffix(s, "m") && strings.count(s, "\x1b[<1;") == 2, s)
	ts.reply_sink = nil
}

@(test)
test_session_keys_route :: proc(t: ^testing.T) {
	for web in ([2]bool{false, true}) {
		testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Up), MOD_CMD, 0, web), 1)
		testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Down), MOD_CMD, 0, web), 1)
	}
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.Down), MOD_CMD | MOD_SHIFT, 0, true), 0)
	testing.expect_value(t, diri_key_equivalent_route(i32(Key_Code.R), MOD_CMD, 'r', false), 0) // File › Rename Session
}
