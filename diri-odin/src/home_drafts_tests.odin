package diri

import "core:strings"
import "core:testing"

// Two projects (/a, /b), one session in each. The launcher MRU already starts with "gui:chat", so
// launchers_record_use never writes the user's MRU file from these tests.
@(private = "file")
hd_test_app :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.group_count = 2
	for g in 0 ..< 2 {
		app.groups[g] = Sidebar_Group{name_len = 1, path_len = 2}
		app.groups[g].name_buf[0] = u8('A' + g)
		copy(app.groups[g].path_buf[:], g == 0 ? "/a" : "/b")
	}
	app.agent_count = 2
	for i in 0 ..< 2 {
		app.agents[i] = Agent_Thread{group = i, id_len = 2, title_len = 2, sort_ts = 100 - i64(i)}
		app.agents[i].id_buf[0] = 't'
		app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'
		app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.notes_hydrated = true
	app.active_agent = 0
	app.prev_active_agent = -1
	app.split_vis.resizing_div = -1
	ws_set(app.launchers.mru_ids[0][:], &app.launchers.mru_lens[0], "gui:chat")
	app.launchers.mru_count = 1
	return app
}

@(private = "file")
hd_geom :: proc(app: ^App_State) -> Sidebar_Geom {
	home_draft_frame_sync(app)
	return compute_sidebar_geom_in_box(app, 0, 52, 244, 0, 900, Rect{0, 0, 244, 900})
}

@(private = "file")
hd_rows :: proc(sg: ^Sidebar_Geom) -> (n: int, first: int) {
	first = -1
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .Draft do continue
		if first < 0 do first = ri
		n += 1
	}
	return
}

@(test)
test_home_draft_one_per_project_and_restore :: proc(t: ^testing.T) {
	app := hd_test_app()
	defer free(app)

	start_new_chat_home(app) // ⌘T from s0 (project A)
	testing.expect_value(t, home_draft_count(app), 1)
	testing.expect_value(t, app.active_agent, -1)
	_ = field_append_text(&app.composer_field, "fix the login bug\nwith details", true)
	sg := hd_geom(app)
	n, ri := hd_rows(&sg)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, home_draft_label(app, sg.rows[ri].agent_idx), "fix the login bug")
	testing.expect(t, home_draft_selected(app, sg.rows[ri].agent_idx))

	// ⌘T again on the draft: same draft, text kept.
	start_new_chat_home(app)
	testing.expect_value(t, home_draft_count(app), 1)
	testing.expect_value(t, field_str(&app.composer_field), "fix the login bug\nwith details")

	// Away to a session: the text leaves the composer and stays with the draft.
	select_agent(app, 1)
	testing.expect_value(t, app.composer_field.len, 0)
	sg = hd_geom(app)
	n, ri = hd_rows(&sg)
	testing.expect_value(t, n, 1)
	testing.expect(t, !home_draft_selected(app, sg.rows[ri].agent_idx), "not selected while a session shows")

	// ⌘T from s1 makes project B's draft; ⌘T on project A comes back to the same draft.
	start_new_chat_home(app)
	testing.expect_value(t, home_draft_count(app), 2)
	testing.expect_value(t, app.new_chat_group, 1)
	start_new_chat_home(app, 0)
	testing.expect_value(t, home_draft_count(app), 2)
	testing.expect_value(t, field_str(&app.composer_field), "fix the login bug\nwith details")
	for _ in 0 ..< 5 do start_new_chat_home(app, 0)
	testing.expect_value(t, home_draft_count(app), 2)

	// ✕ on the shown draft drops it.
	i := home_draft_find(app, 0)
	home_draft_discard(app, i)
	testing.expect_value(t, home_draft_count(app), 1)
	testing.expect_value(t, home_draft_find(app, 0), -1)
}

@(test)
test_home_draft_entry_points_share_one_draft :: proc(t: ^testing.T) {
	app := hd_test_app()
	defer free(app)

	start_new_chat_home(app, 0) // ⌘T / ⌘N / New row / project '+' / ⌘P all call this
	d := home_draft_find(app, 0)
	testing.expect(t, d >= 0)
	select_agent(app, 1)

	execute_launcher_item(app, Launcher_Item{kind = .Gui_Chat, id = "gui:chat"}, 0) // launcher Chat item
	testing.expect_value(t, home_draft_find(app, 0), d)
	select_agent(app, 1)

	_ = add_or_select_project_folder(app, "/a/") // ⌘P on an existing project
	start_new_chat_home(app, app.new_chat_group)
	testing.expect_value(t, home_draft_find(app, 0), d)
	select_agent(app, 1)

	// Sidebar row click selects the same draft.
	sg := hd_geom(app)
	_, ri := hd_rows(&sg)
	testing.expect(t, ri >= 0)
	r := sg.rows[ri].r
	home_draft_click(app, &sg, ri, r.x + 40, r.y + r.h * 0.5)
	testing.expect(t, home_draft_selected(app, d))
	testing.expect_value(t, home_draft_count(app), 1)

	// A project whose draft is a ⌘D pane focuses that pane instead of making another draft.
	select_agent(app, 1)
	testing.expect(t, split_open_draft(app, .Row)) // [s1 | new session] in project B
	select_agent(app, 0)
	start_new_chat_home(app, 1)
	testing.expect(t, app.split_home_draft != 0, "the ⌘D draft pane is focused")
	testing.expect_value(t, home_draft_find(app, 1), -1)
}

@(test)
test_home_draft_promotes_in_place :: proc(t: ^testing.T) {
	app := hd_test_app()
	defer free(app)

	start_new_chat_home(app, 0)
	_ = field_append_text(&app.composer_field, "write the release notes", true)
	sg := hd_geom(app)
	_, ri := hd_rows(&sg)
	draft_y := sg.rows[ri].r.y

	// Offline send: the thread appears at the top of project A and is selected.
	submit_prompt(app, field_str(&app.composer_field))
	testing.expect_value(t, app.active_agent, 0)
	testing.expect_value(t, app.agents[0].group, 0)
	app.agents[0].sort_ts = 200 // the newest send in the project (the daemon reports it)
	sg = hd_geom(app)
	n, _ := hd_rows(&sg)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, home_draft_count(app), 0)
	new_y: f32 = -1
	for k in 0 ..< sg.row_count {
		if sg.rows[k].kind == .Agent && sg.rows[k].agent_idx == 0 do new_y = sg.rows[k].r.y
	}
	testing.expect_value(t, new_y, draft_y)
	testing.expect_value(t, app.composer_field.len, 0)

	// A terminal launched from a draft also replaces it.
	start_new_chat_home(app, 1)
	testing.expect_value(t, home_draft_count(app), 1)
	home_draft_note_start(app)
	app.active_agent = 1 // the launched session is shown
	sg = hd_geom(app)
	testing.expect_value(t, home_draft_count(app), 0)
}

@(test)
test_home_draft_layout_round_trip :: proc(t: ^testing.T) {
	a := hd_test_app()
	defer free(a)
	start_new_chat_home(a, 1)
	_ = field_append_text(&a.composer_field, "refactor \"auth\"\nsecond line", true)
	start_new_chat_home(a, 0) // empty draft in A, shown
	home_draft_frame_sync(a)
	testing.expect_value(t, home_draft_count(a), 2)
	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(a, &sb)
	testing.expect(t, strings.contains(strings.to_string(sb), `"drafts":[`))

	b := hd_test_app()
	defer free(b)
	layout_restore_from_bytes(b, sb.buf[:])
	testing.expect_value(t, home_draft_count(b), 2)
	ib := home_draft_find(b, 1)
	testing.expect(t, ib >= 0)
	testing.expect_value(t, hd_text(&b.home_drafts.d[ib]), "refactor \"auth\"\nsecond line")
	testing.expect_value(t, b.active_agent, -1)
	testing.expect_value(t, b.new_chat_group, 0)
	testing.expect(t, home_draft_selected(b, home_draft_find(b, 0)))

	// Same bytes after restore.
	sb2 := strings.builder_make(context.temp_allocator)
	layout_serialize(b, &sb2)
	testing.expect_value(t, strings.to_string(sb2), strings.to_string(sb))

	// A draft whose project is gone is dropped.
	c := hd_test_app()
	defer free(c)
	doc := `{"version":1,"splits":[],"active":{"pane":{"k":"chat","id":"t0"}},"drafts":[{"project":"/gone","text":"x"},{"project":"/a","text":"y"},{"project":"/a","text":"dup"}]}`
	layout_restore_from_bytes(c, transmute([]u8)doc)
	testing.expect_value(t, home_draft_count(c), 1)
	testing.expect_value(t, hd_text(&c.home_drafts.d[home_draft_find(c, 0)]), "y")
}

// A space exists even in a fresh installation with no projects. Reuse the
// layout written by the previous picker, including a separate No project draft.
@(test)
test_space_chat_empty_and_saved_drafts :: proc(t: ^testing.T) {
	a := hd_test_app()
	defer free(a)
	a.agent_count, a.group_count, a.active_agent = 0, 0, -1
	g := space_chat_draft(0)
	first := hd_geom(a)
	testing.expect_value(t, first.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	testing.expect_value(t, a.active_agent, -1)
	testing.expect_value(t, home_draft_count(a), 0)
	start_new_chat_home(a, -1)
	_ = field_append_text(&a.composer_field, "loose", true)
	space_chat_open(a, 0)
	_ = field_append_text(&a.composer_field, "space words", true)
	home_draft_frame_sync(a)
	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(a, &sb)
	b := hd_test_app()
	defer free(b)
	b.agent_count, b.group_count, b.active_agent = 0, 0, -1
	layout_restore_from_bytes(b, sb.buf[:])
	testing.expect_value(t, b.new_chat_group, g)
	testing.expect_value(t, field_str(&b.composer_field), "space words")
	restored := hd_geom(b)
	testing.expect_value(t, restored.rows[3].kind, Sidebar_Item_Kind.Draft)
	testing.expect_value(t, restored.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	testing.expect_value(t, restored.row_count, 4)
	start_new_chat_home(b, -1)
	testing.expect_value(t, field_str(&b.composer_field), "loose")
	space_chat_open(b, 0)
	testing.expect_value(t, field_str(&b.composer_field), "space words")
	testing.expect_value(t, b.agent_count, 0)
}
