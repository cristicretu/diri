package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// What diri_open_browser sends, through the client and the frame that places it.
@(private = "file")
at_open :: proc(chat, url: string, tab := "", split := "right", title := "") {
	c := &g_app.client
	line := fmt.tprintf(`{{"ev":"open_tool_tab","kind":"browser","url":"%s","title":"%s","split":"%s","target_session_id":"%s","reuse":true,"tab":"%s"}}`, url, title, split, chat, tab)
	_ = daemon_client_apply_line(c, line)
	agent_panes_tick(&g_app)
}

@(private = "file")
at_urls :: proc(app: ^App_State) -> string {
	list := make([dynamic]string, context.temp_allocator)
	#reverse for &a, i in app.agents[:app.agent_count] { // new rows go on top: oldest first
		if row_kind(&a) == .Browser do append(&list, browser_tab_url(app_browser_for_agent(app, i)))
	}
	return strings.join(list[:], " ", context.temp_allocator)
}

@(private = "file")
at_idx :: proc(app: ^App_State, url: string) -> int {
	for i in 0 ..< app.agent_count do if bt := app_browser_for_agent(app, i); bt != nil && browser_tab_url(bt) == url do return i
	return -1
}

@(test)
test_agent_pages_share_one_tab :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved := new(App_State)
	saved^ = g_app
	saved_w := g_written
	g_written = {inline_ = true}
	app := &g_app
	app.client = {}
	daemon_client_init(&app.client, "", "", "")
	defer {
		daemon_client_destroy(&app.client)
		written_forget()
		g_written = saved_w
		g_app = saved^
		free(saved)
	}
	app.splits, app.browser_used, app.sb_drag = {}, {}, {}
	app.group_count, app.agent_count = 0, 2
	for id, i in ([2]string{"t-a", "t-b"}) {
		app.agents[i] = {group = -1, data = Chat_Data{}}
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
	}
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = 0, -1, -1, -1
	app.beh.focused_id = ID_COMPOSER_INPUT
	active :: proc() -> string {return agent_id(&g_app.agents[g_app.active_agent])}

	// Round after round, and the same one again: one tab, beside the chat, the keyboard still in the box.
	at_open("t-a", "file:///r/1.html", title = "Round one")
	at_open("t-a", "file:///r/2.html", title = "Round two")
	at_open("t-a", "file:///r/2.html?v=1")
	at_open("t-a", "file:///r/2.html?v=1")
	testing.expect_value(t, at_urls(app), "file:///r/2.html?v=1")
	testing.expect_value(t, agent_title(&app.agents[at_idx(app, "file:///r/2.html?v=1")], app.locale), "Round two")
	testing.expect_value(t, active(), "t-a")
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
	si := split_active_index(app)
	testing.expect(t, si >= 0 && app.splits[si].pane_count == 2, "a split of two")

	// A named tab stays; its name finds it again. The usual tab is still the usual tab.
	at_open("t-a", "https://sim.test/1", tab = "simulator")
	at_open("t-a", "file:///r/3.html")
	at_open("t-a", "https://sim.test/2", tab = "simulator")
	testing.expect_value(t, at_urls(app), "file:///r/3.html https://sim.test/2")
	// Open already under a name: that one, not a second copy.
	at_open("t-a", "https://sim.test/2")
	testing.expect_value(t, at_urls(app), "file:///r/3.html https://sim.test/2")

	// Another chat has its own, and doesn't touch what is on screen.
	at_open("t-b", "file:///r/b.html")
	testing.expect_value(t, at_urls(app), "file:///r/3.html https://sim.test/2 file:///r/b.html")
	testing.expect_value(t, active(), "t-a")

	// Being marked up, or its address being typed in: left alone.
	bt := app_browser_for_agent(app, at_idx(app, "file:///r/b.html"))
	bt.editing_url = true
	at_open("t-b", "file:///r/c.html")
	testing.expect_value(t, at_urls(app), "file:///r/3.html https://sim.test/2 file:///r/b.html file:///r/c.html")
	bt.editing_url = false

	// The person typed an address in it: theirs now.
	bt = app_browser_for_agent(app, at_idx(app, "file:///r/3.html"))
	browser_tab_begin_url_edit(bt)
	field_clear(&bt.url_field)
	field_append_text(&bt.url_field, "https://news.test", false)
	browser_apply_toolbar_action(app, bt, .Navigate_Url)
	at_open("t-a", "file:///r/4.html")
	testing.expect(t, at_idx(app, "https://news.test") >= 0 && at_idx(app, "file:///r/4.html") >= 0, at_urls(app))

	// Taken out of the split: the next page brings it back beside its chat.
	ti := at_idx(app, "file:///r/4.html")
	s2, p2 := find_split_for_agent(app, ti)
	if testing.expect(t, s2 >= 0) do split_remove_pane(app, s2, p2)
	testing.expect(t, !is_agent_visible(app, ti))
	at_open("t-a", "file:///r/5.html")
	testing.expect(t, is_agent_visible(app, at_idx(app, "file:///r/5.html")))
	testing.expect_value(t, active(), "t-a")
}

@(private = "file")
at_app :: proc() -> ^App_State {
	a := new(App_State)
	a.active_agent, a.prev_active_agent, a.new_chat_group, a.split_vis.resizing_div = 0, -1, -1, -1
	a.agent_count = 1
	a.agents[0] = {group = -1, data = Chat_Data{}}
	a.agents[0].id_len = copy(a.agents[0].id_buf[:], "t-a")
	return a
}

// After a restart the tab is still the chat's, on the page it showed last.
@(test)
test_agent_tab_survives_a_restart :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved_w := g_written
	g_written = {}
	defer {
		written_forget()
		g_written = saved_w
	}
	a := at_app()
	defer free(a)
	chat :: "t-a"
	idx := create_browser_session(a, -1, "file:///r/1.html", show = false)
	if !testing.expect(t, idx >= 0) do return
	agent_tab_opened(a, idx, chat, "simulator")
	testing.expect(t, agent_pane_put(a, idx, find_agent_idx_by_id(a, chat), .Right))
	before := layout_signature(a)
	testing.expect(t, agent_tab_reuse(a, chat, "simulator", "file:///r/2.html", "", .Right))
	testing.expect(t, layout_signature(a) != before, "the page that took its place is saved")

	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(a, &sb)
	b := at_app()
	defer free(b)
	layout_restore_from_bytes(b, sb.buf[:])
	testing.expect_value(t, at_urls(b), "file:///r/2.html")
	testing.expect(t, agent_tab_reuse(b, chat, "simulator", "file:///r/3.html", "", .Right))
	testing.expect_value(t, at_urls(b), "file:///r/3.html")
}

// Two chats, t-a on screen, and a folder with real pages in it: what opens by itself is looked at on disk.
@(private = "file")
at_begin :: proc(name: string) -> (saved: ^App_State, saved_w: Written_State, dir: string) {
	saved = new(App_State)
	saved^ = g_app
	saved_w = g_written
	g_written = {inline_ = true}
	app := &g_app
	app.client = {}
	daemon_client_init(&app.client, "", "", "")
	app.splits, app.browser_used, app.sb_drag, app.beh = {}, {}, {}, {}
	app.group_count, app.agent_count = 0, 2
	for id, i in ([2]string{"t-a", "t-b"}) {
		app.agents[i] = {group = -1, data = Chat_Data{}}
		app.agents[i].id_len = copy(app.agents[i].id_buf[:], id)
	}
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = 0, -1, -1, -1
	dir = fmt.aprintf("%s/diri-%s-%d", TEST_TMP, name, os.get_pid())
	_ = os.make_directory_all(dir)
	for n in 1 ..= 3 do _ = os.write_entire_file(fmt.tprintf("%s/%d.html", dir, n), "<!doctype html><html><body><p>Page</p></body></html>")
	return
}

@(private = "file")
at_end :: proc(saved: ^App_State, saved_w: Written_State, dir: string) {
	daemon_client_destroy(&g_app.client)
	written_forget()
	g_written = saved_w
	g_app = saved^
	free(saved)
	os.remove_all(dir)
	delete(dir)
}

@(private = "file")
at_wrote :: proc(app: ^App_State, chat, path: string, tick := true) {
	written_add(chat, path, true)
	for &f in g_written.files[:g_written.n] do f.at_ms = 0 // settled
	if tick do written_tick(app)
}

// A page the agent wrote while its chat was off screen waits to open. Once the agent asks for a newer
// one itself, the older page doesn't come and take its place.
@(test)
test_agent_page_outlives_an_older_one_waiting :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved, saved_w, dir := at_begin("waiting")
	defer at_end(saved, saved_w, dir)
	app := &g_app
	one, two, three := fmt.tprintf("%s/1.html", dir), fmt.tprintf("%s/2.html", dir), fmt.tprintf("%s/3.html", dir)

	at_wrote(app, "t-b", one)
	testing.expect_value(t, at_urls(app), "")
	// A named tab is beside the usual one: it says nothing about what goes there.
	at_open("t-b", "https://sim.test/1", tab = "simulator")
	testing.expect(t, g_written.n == 1 && g_written.files[0].page, "still waiting")
	at_open("t-b", written_url(two))
	select_agent(app, find_agent_idx_by_id(app, "t-b"))
	written_tick(app)
	testing.expect_value(t, at_urls(app), fmt.tprintf("https://sim.test/1 %s", written_url(two)))
	testing.expect_value(t, g_written.n, 0)
	// Written after that: newer, so it does.
	at_wrote(app, "t-b", three)
	testing.expect_value(t, at_urls(app), fmt.tprintf("https://sim.test/1 %s", written_url(three)))
}

// The tab a restart brought back takes the next page that opens by itself. A running app keeps its tab.
@(test)
test_written_page_uses_the_chats_tab :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved, saved_w, dir := at_begin("restart")
	defer at_end(saved, saved_w, dir)
	app := &g_app
	one, two := fmt.tprintf("%s/1.html", dir), fmt.tprintf("%s/2.html", dir)

	at_open("t-a", written_url(one))
	sb := strings.builder_make(context.temp_allocator)
	layout_serialize(app, &sb)
	written_forget() // a new process knows nothing of what was opened
	b := at_app()
	defer free(b)
	layout_restore_from_bytes(b, sb.buf[:])
	testing.expect_value(t, at_urls(b), written_url(one))
	at_wrote(b, "t-a", two)
	testing.expect_value(t, at_urls(b), written_url(two))

	at_open("t-b", "http://localhost:3000")
	select_agent(app, find_agent_idx_by_id(app, "t-b"))
	at_wrote(app, "t-b", two)
	testing.expect_value(t, at_urls(app), fmt.tprintf("%s http://localhost:3000 %s", written_url(one), written_url(two)))
}

// Each way the person takes a tab somewhere else makes it theirs, and that is saved.
@(test)
test_agent_tab_changes_hands :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved, saved_w, dir := at_begin("hands")
	saved_sug := g_bsug // a line each: together the compiler takes minutes (scripts/big_copies.py)
	saved_menu := g_browser_srv_menu
	defer {
		g_bsug = saved_sug
		g_browser_srv_menu = saved_menu
		at_end(saved, saved_w, dir)
	}
	app := &g_app
	g_bsug = {in_flight = true} // no real look
	s := &g_bsug.running[0]
	s.kind, s.port, s.pid = .Running, 5173, 4242
	s.url_len = copy(s.url[:], "http://localhost:5173")
	g_bsug.running_n, g_bsug.other_at_ms = 1, live_now_ms() + 1000

	for how, n in ([3]string{"typed", "server menu", "suggestion"}) {
		page := fmt.tprintf("http://localhost:3000/%d", n)
		at_open("t-a", page)
		bt := app_browser_for_agent(app, at_idx(app, page))
		if !testing.expect(t, bt != nil, how) do return
		sig := layout_signature(app)
		switch n {
		case 0:
			browser_tab_begin_url_edit(bt)
			field_clear(&bt.url_field)
			field_append_text(&bt.url_field, "http://localhost:5173", false)
			browser_apply_toolbar_action(app, bt, .Navigate_Url)
		case 1:
			browser_srv_menu_open(app, bt, Rect{600, 10, 28, 28}, 900, 600)
			browser_srv_menu_apply(app, 0)
			behavior_dismiss_top(&app.beh)
		case 2:
			bt.sug[0], bt.sug_count, bt.sug_sel = s^, 1, 0
			browser_apply_toolbar_action(app, bt, .Open_Suggestion)
		}
		testing.expect_value(t, browser_tab_url(bt), "http://localhost:5173")
		testing.expectf(t, bt.chat_len == 0, "%s: still the agent's", how)
		testing.expectf(t, layout_signature(app) != sig, "%s: not saved", how)
		at_open("t-a", fmt.tprintf("http://localhost:3000/after-%d", n))
		testing.expectf(t, browser_tab_url(bt) == "http://localhost:5173", "%s: taken back", how)
	}
}

@(test)
test_agent_tab_long_names_stay_apart :: proc(t: ^testing.T) {
	when !HAS_BROWSER do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	saved, saved_w, dir := at_begin("names")
	defer at_end(saved, saved_w, dir)
	app := &g_app
	same :: "the checkout page as it looks on a "
	at_open("t-a", "https://a.test/1", tab = same + "phone")
	at_open("t-a", "https://b.test/1", tab = same + "laptop")
	testing.expect_value(t, at_urls(app), "https://a.test/1 https://b.test/1")
	at_open("t-a", "https://a.test/2", tab = same + "phone")
	testing.expect_value(t, at_urls(app), "https://a.test/2 https://b.test/1")
}
