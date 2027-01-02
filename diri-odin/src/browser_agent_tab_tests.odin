package diri

import "core:fmt"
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
