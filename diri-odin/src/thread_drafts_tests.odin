package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Chats t0 and t1 in project /a, t2 and t3 in /b.
@(private = "file")
td_seed :: proc(app: ^App_State) {
	app.locale = .EN
	app.group_count = 2
	for g in 0 ..< 2 {
		app.groups[g] = Sidebar_Group{name_len = 1, path_len = 2}
		app.groups[g].name_buf[0] = u8('A' + g)
		copy(app.groups[g].path_buf[:], g == 0 ? "/a" : "/b")
	}
	app.agent_count = 4
	for i in 0 ..< 4 {
		app.agents[i] = Agent_Thread{group = i / 2, id_len = 2, title_len = 2, sort_ts = 100 - i64(i)}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'
		app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true
	app.active_agent = -1
	app.prev_active_agent = -1
	app.new_chat_group = -1
	app.split_vis.resizing_div = -1
	ws_set(app.launchers.mru_ids[0][:], &app.launchers.mru_lens[0], "gui:chat")
	app.launchers.mru_count = 1
}

@(private = "file")
td_app :: proc() -> ^App_State {
	app := new(App_State)
	td_seed(app)
	return app
}

@(private = "file")
td_app_free :: proc(app: ^App_State) {
	thread_drafts_destroy(app)
	for a in app.composer_attachments do delete(a)
	delete(app.composer_attachments)
	free(app)
}

@(private = "file")
td_type :: proc(app: ^App_State, s: string) {_ = field_append_text(&app.composer_field, s, true)}

@(private = "file")
td_trim :: proc(app: ^App_State) {
	app.composer_field.len = len(strings.trim_right_space(td_text(app)))
}

@(private = "file")
td_text :: proc(app: ^App_State) -> string {return field_str(&app.composer_field)}

@(private = "file")
td_dir :: proc(name: string) -> string {
	d := fmt.tprintf("%s/diri-thread-drafts-%s-%d", os.get_env("TMPDIR", context.temp_allocator), name, os.get_pid())
	_ = os.make_directory(d)
	return d
}

@(test)
test_thread_draft_switching_chats :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)

	select_agent(app, 0)
	td_type(app, "drop the old index")
	app.composer_field.cursor, app.composer_field.sel_anchor = 8, 5
	select_agent(app, 2)
	testing.expect_value(t, td_text(app), "")
	td_type(app, "bump the SDK")

	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "drop the old index")
	testing.expect_value(t, app.composer_field.cursor, 8)
	testing.expect_value(t, field_selected_text(&app.composer_field), "the")
	select_agent(app, 2)
	testing.expect_value(t, td_text(app), "bump the SDK")
	testing.expect_value(t, app.composer_field.cursor, len("bump the SDK"))

	// Clicking the chat already shown leaves the composer alone.
	app.composer_field.cursor = 3
	select_agent(app, 2)
	testing.expect_value(t, app.composer_field.cursor, 3)

	// A chat shown without select_agent (the daemon's sync, a send) is caught by the frame's check.
	app.active_agent = 1
	thread_draft_bind(app)
	testing.expect_value(t, td_text(app), "")
	app.active_agent = 0
	thread_draft_bind(app)
	testing.expect_value(t, td_text(app), "drop the old index")

	// Emptied by hand: no draft is left behind.
	field_clear(&app.composer_field)
	select_agent(app, 2)
	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "")
	testing.expect_value(t, thread_draft_preview(app, td_key_agent(app, 0)), "")
}

@(test)
test_thread_draft_home_and_back :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)

	select_agent(app, 0)
	td_type(app, "reply to t0")
	start_new_chat_home(app)
	testing.expect_value(t, td_text(app), "")
	td_type(app, "a new idea")
	home_draft_frame_sync(app)
	select_agent(app, 1)
	testing.expect_value(t, td_text(app), "")
	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "reply to t0")
	start_new_chat_home(app)
	testing.expect_value(t, td_text(app), "a new idea")

	// The daemon's sync can put a chat up over the home: the home's words stay with the home.
	home_draft_frame_sync(app)
	app.active_agent = 1
	thread_draft_bind(app)
	testing.expect_value(t, td_text(app), "")
	start_new_chat_home(app)
	testing.expect_value(t, td_text(app), "a new idea")

	// Typed on a home with no draft (the last session was closed): not carried into a chat.
	home_draft_discard(app, hd_current(app))
	app.active_agent, app.home_drafts.cur1 = -1, 0
	thread_draft_bind(app)
	field_clear(&app.composer_field)
	td_type(app, "typed on an empty home")
	select_agent(app, 3)
	testing.expect_value(t, td_text(app), "")
	start_new_chat_home(app, app.new_chat_group)
	testing.expect_value(t, td_text(app), "typed on an empty home")
}

@(test)
test_thread_draft_split_panes :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)

	select_agent(app, 0)
	td_type(app, "left side\nsecond line")
	testing.expect(t, split_put(app, 2, app.active_agent, .Right, true))
	testing.expect_value(t, app.active_agent, 2)
	testing.expect_value(t, td_text(app), "")
	td_type(app, "right side")
	si := split_active_index(app)

	focus_split_pane(app, si, 0)
	testing.expect_value(t, td_text(app), "left side\nsecond line")
	testing.expect_value(t, thread_draft_preview(app, td_key_agent(app, 2)), "right side")
	focus_split_pane(app, si, 1)
	testing.expect_value(t, td_text(app), "right side")
	testing.expect_value(t, thread_draft_preview(app, td_key_agent(app, 0)), "left side")

	// ⌘D draft panes keep theirs too, and clicking the pane already focused changes nothing.
	testing.expect(t, split_open_draft(app, .Column))
	testing.expect_value(t, td_text(app), "")
	td_type(app, "a third thing")
	serial := app.split_home_draft
	_, dpi := split_find_draft(app, serial)
	focus_split_pane(app, si, dpi)
	testing.expect_value(t, td_text(app), "a third thing")
	focus_split_pane(app, si, 0)
	testing.expect_value(t, td_text(app), "left side\nsecond line")
	_, dpi = split_find_draft(app, serial)
	focus_split_pane(app, si, dpi)
	testing.expect_value(t, td_text(app), "a third thing")
}

@(test)
test_thread_draft_send_clears_only_that_chat :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)
	dir := td_dir("send")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/thread-drafts.json", dir)
	thread_drafts_init(app, path)

	select_agent(app, 1)
	td_type(app, "keep me")
	select_agent(app, 0)
	td_type(app, "send me")
	app.elapsed_sec = 10
	testing.expect(t, !thread_drafts_tick(app))
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, strings.contains(string(raw), "send me") && strings.contains(string(raw), "keep me"))

	submit_prompt(app, td_text(app)) // offline: the message goes into the row itself
	testing.expect_value(t, td_text(app), "")
	// Off disk at once, not a second later.
	raw, _ = os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, !strings.contains(string(raw), "send me"))
	testing.expect(t, strings.contains(string(raw), "keep me"))
	select_agent(app, 1)
	testing.expect_value(t, td_text(app), "keep me")
	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "")
}

@(test)
test_thread_draft_close_and_undo :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)
	dir := td_dir("close")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/thread-drafts.json", dir)
	thread_drafts_init(app, path)

	select_agent(app, 3)
	td_type(app, "half a thought")
	thread_drafts_flush(app)
	close_session_at(app, 3)
	testing.expect_value(t, td_text(app), "")
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, !strings.contains(string(raw), "half a thought"), "a closed chat's words leave the disk")
	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "")

	testing.expect(t, undo_close_session(app))
	testing.expect_value(t, agent_id(&app.agents[app.active_agent]), "t3")
	testing.expect_value(t, td_text(app), "half a thought")

	// With no undo it is gone for good.
	close_session_at(app, app.active_agent, false)
	testing.expect_value(t, len(app.thread_drafts.d), 0)
}

@(test)
test_thread_draft_disk_roundtrip :: proc(t: ^testing.T) {
	dir := td_dir("disk")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/thread-drafts.json", dir)
	img := fmt.tprintf("%s/shot.png", dir)
	testing.expect(t, os.write_entire_file(img, "x") == nil)

	app := td_app()
	thread_drafts_init(app, path)
	select_agent(app, 0)
	td_type(app, "line \"one\"\nțară 你好")
	app.composer_field.cursor = 4
	select_agent(app, 2)
	td_type(app, "see notes")
	append(&app.composer_attachments, strings.clone(img)) // attached without a place in the text
	thread_drafts_flush(app) // typed within the last second, then quit
	td_app_free(app)

	testing.expect(t, !os.exists(fmt.tprintf("%s.tmp", path)))
	app = td_app()
	defer td_app_free(app)
	thread_drafts_init(app, path)
	testing.expect_value(t, len(app.thread_drafts.d), 2)
	app.active_agent = 0 // as the first sync does
	thread_draft_bind(app)
	testing.expect_value(t, td_text(app), "line \"one\"\nțară 你好")
	testing.expect_value(t, app.composer_field.cursor, 4)
	select_agent(app, 2)
	testing.expect_value(t, td_text(app), "see notes")
	testing.expect_value(t, len(app.composer_attachments), 1)
	if len(app.composer_attachments) == 1 do testing.expect_value(t, app.composer_attachments[0], img)

	// A damaged file is no drafts, not a crash.
	testing.expect(t, os.write_entire_file(path, `{"version":1,"drafts":[{"thread":`) == nil)
	bad := td_app()
	defer td_app_free(bad)
	thread_drafts_init(bad, path)
	testing.expect_value(t, len(bad.thread_drafts.d), 0)
}

@(test)
test_thread_draft_cap_keeps_newest :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)
	id := &app.agents[0]
	for i in 0 ..< THREAD_DRAFT_CAP + 10 {
		app.active_agent = -1
		thread_draft_bind(app)
		ws_set(id.id_buf[:], &id.id_len, fmt.tprintf("chat-%d", i))
		select_agent(app, 0)
		td_type(app, fmt.tprintf("draft %d", i))
	}
	select_agent(app, 1)
	testing.expect_value(t, len(app.thread_drafts.d), THREAD_DRAFT_CAP)
	testing.expect_value(t, thread_draft_preview(app, td_key_make("chat-9")), "")
	testing.expect_value(t, thread_draft_preview(app, td_key_make("chat-10")), "draft 10")
	out := string(thread_drafts_serialize(&app.thread_drafts))
	testing.expect_value(t, strings.count(out, `"thread":`), THREAD_DRAFT_CAP)
	testing.expect(t, strings.index(out, "chat-73") < strings.index(out, "chat-10\""), "newest first")
}

@(test)
test_thread_draft_rename_follows_the_real_id :: proc(t: ^testing.T) {
	app := td_app()
	defer td_app_free(app)
	select_agent(app, 0)
	td_type(app, "a follow-up")
	thread_draft_rename(app, td_key_make("t0"), td_key_make("t-real"))
	ws_set(app.agents[0].id_buf[:], &app.agents[0].id_len, "t-real")
	thread_draft_bind(app)
	testing.expect_value(t, td_text(app), "a follow-up")
	select_agent(app, 1)
	select_agent(app, 0)
	testing.expect_value(t, td_text(app), "a follow-up")
}

// Quotes, pasted text, context chips and images placed in the text belong to the app itself, so this
// one runs on g_app.
@(test)
test_thread_draft_chips_quotes_images :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	dir := td_dir("chips")
	defer os.remove_all(dir)
	img := fmt.tprintf("%s/shot.png", dir)
	testing.expect(t, os.write_entire_file(img, "x") == nil)

	composer_clear_attachments(&g_app)
	saved := new(App_State)
	saved^ = g_app
	saved.composer_attachments = nil
	defer free(saved)
	clean :: proc() {
		thread_drafts_destroy(&g_app)
		field_clear(&g_app.composer_field)
		composer_clear_attachments(&g_app)
		composer_quotes_clear()
		composer_paste_clear()
		composer_context_clear()
	}
	clean()
	g_app.home_drafts = {}
	g_app.splits = {}
	g_app.undo_closed_count = 0
	g_app.client.has_state = false
	g_app.client.fd = nil
	td_seed(&g_app)
	defer {
		clean()
		delete(g_app.composer_attachments) // made with this test's allocator
		g_app = saved^
	}
	app := &g_app

	big := strings.repeat("log line\n", 5000, context.temp_allocator)
	fill :: proc(t: ^testing.T, app: ^App_State, img, big: string) {
		_ = composer_context_add(Context_Chip{kind = .PR, token = "#42", label = "Fix login", pr_number = 42, pr_title = "Fix login"})
		td_type(app, "compare #42 with ")
		testing.expect(t, composer_add_attachment(app, img))
		td_type(app, " today")
		app.composer_field.cursor = len("compare #42 with ") + 4 // right after the image
		_ = composer_quote_add("picked words", "Claude", true, prefix = "main.odin:12")
		_ = composer_paste_chip_add(big)
	}
	check :: proc(t: ^testing.T, app: ^App_State, img, big: string, loc := #caller_location) {
		testing.expect_value(t, composer_inline_export(app, td_text(app)), "compare #42 with [Image 1]\n\n> [2]\n> main.odin:12\n> picked words\n\ntoday", loc)
		testing.expect_value(t, app.composer_field.cursor, len("compare #42 with ") + 9, loc) // after the quote, at the start of "today"
		testing.expect_value(t, app.composer_field.len, len("compare #42 with  today") + 8, loc) // spaces and all
		testing.expect_value(t, g_cq.q[0].who, "Claude", loc)
		testing.expect_value(t, len(app.composer_attachments), 1, loc)
		testing.expect_value(t, g_cq.n, 1, loc)
		testing.expect_value(t, g_cq.q[0].prefix, "main.odin:12", loc)
		testing.expect_value(t, g_paste_chips.n, 1, loc)
		testing.expect(t, g_paste_chips.chips[0].text == big, "pasted text kept whole", loc = loc)
		testing.expect(t, composer_context_find_token("#42") != nil, "context chip kept", loc = loc)
	}
	empty :: proc(t: ^testing.T, app: ^App_State, loc := #caller_location) {
		testing.expect_value(t, app.composer_field.len, 0, loc)
		testing.expect_value(t, len(app.composer_attachments), 0, loc)
		testing.expect_value(t, g_cq.n + g_paste_chips.n + g_ctx_chips.n, 0, loc)
	}

	select_agent(app, 0)
	fill(t, app, img, big)
	select_agent(app, 2)
	empty(t, app)
	select_agent(app, 0)
	check(t, app, img, big)

	// And through the file.
	bytes := strings.clone(string(thread_drafts_serialize(&app.thread_drafts)), context.temp_allocator)
	start_new_chat_home(app, 0)
	empty(t, app)
	thread_drafts_destroy(app)
	thread_drafts_parse(&app.thread_drafts, transmute([]u8)bytes)
	select_agent(app, 0)
	check(t, app, img, big)
	start_new_chat_home(app, 0)

	// Picked in a browser tab that has no chat beside it: it joins the draft of the next chat shown.
	g_app.agents[3].data = Browser_Data{}
	select_agent(app, 3)
	empty(t, app)
	_ = composer_quote_add("<button>", "example.com", true)
	select_agent(app, 0)
	testing.expect_value(t, g_cq.n, 2)
	testing.expect_value(t, composer_inline_export(app, td_text(app)), "compare #42 with [Image 1]\n\n> [2]\n> main.odin:12\n> picked words\n\ntoday\n\n> [3]\n> <button>")
	composer_quote_remove(1)
	td_trim(app)
	app.composer_field.cursor = len("compare #42 with ") + 9
	check(t, app, img, big)
	start_new_chat_home(app, 0)

	// A new-session draft keeps its pasted text, and no chat picks it up.
	td_type(app, "read this")
	_ = composer_paste_chip_add(big)
	home_draft_frame_sync(app)
	select_agent(app, 1)
	empty(t, app)
	start_new_chat_home(app, 0)
	testing.expect_value(t, td_text(app), "read this")
	testing.expect_value(t, g_paste_chips.n, 1)

	// Pasted text past the disk budget stays in memory; the words are still written.
	select_agent(app, 1)
	td_type(app, "huge")
	_ = composer_paste_chip_add(strings.repeat("x", THREAD_DRAFT_PASTE_MAX + 1, context.temp_allocator))
	select_agent(app, 2)
	out := thread_drafts_serialize(&app.thread_drafts)
	testing.expect(t, len(out) < THREAD_DRAFT_PASTE_MAX)
	testing.expect(t, strings.contains(string(out), `"huge"`))
	select_agent(app, 1)
	testing.expect_value(t, g_paste_chips.n, 1)
}
