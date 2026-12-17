package diri

import "core:fmt"
import "core:testing"

// The session on screen is remembered by id. Its row index is found again whenever the rows move.
@(test)
test_active_session_follows_its_id :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.onboarding_completed = true
	app.active_agent, app.prev_active_agent = -1, -1
	app.split_vis.resizing_div = -1
	daemon_client_init(&app.client, "", "", "")
	defer daemon_client_destroy(&app.client)
	arrive :: proc(app: ^App_State, ids: ..string) {
		list := ""
		for id, i in ids do list = fmt.tprintf(`%s%s{{"id":"%s","group_idx":0,"title":"%s","updated_at":%d,"messages":[{{"from_user":true,"text":"hi"}}]}}`, list, i > 0 ? "," : "", id, id, 100 - i)
		_ = daemon_client_apply_line(&app.client, fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[{{"name":"A","path":"/a"}}],"threads":[%s]}}}}`, list))
		sync_app_from_daemon(app)
	}
	on :: proc(app: ^App_State) -> string {
		if app.active_agent < 0 do return "home"
		return agent_id(&app.agents[app.active_agent])
	}
	agree :: proc(t: ^testing.T, app: ^App_State, want: string, loc := #caller_location) {
		testing.expect_value(t, on(app), want, loc = loc)
		testing.expect_value(t, app_active_thread_id(app), want == "home" ? "" : want, loc = loc)
	}

	arrive(app, "t-a", "t-b", "t-c")
	agree(t, app, "t-a") // the first launch opens the newest
	select_agent(app, find_agent_idx_by_id(app, "t-b"))
	agree(t, app, "t-b")
	arrive(app, "t-new", "t-c", "t-a", "t-b")
	agree(t, app, "t-b")

	// A row goes above it, then one is dragged past it.
	agent_row_remove(app, find_agent_idx_by_id(app, "t-new"))
	agree(t, app, "t-b")
	_ = reorder_session_local(app, find_agent_idx_by_id(app, "t-b"), 0, false)
	agree(t, app, "t-b")

	// A chat whose messages have not arrived: the id moves with the choice, so a message typed now
	// can't go to the chat that was there before.
	for &th in app.client.state.threads do if th.id == "t-c" {
		delete(th.id)
		th.id = fmt.aprintf("t-gone")
	}
	select_agent(app, find_agent_idx_by_id(app, "t-c"))
	agree(t, app, "t-c")
	testing.expect(t, app_active_store_thread(app) == nil)

	// The Changes tab is a row like any other: news from the daemon doesn't take you off it.
	i := alloc_agent_at_front(app)
	app.agents[i] = Agent_Thread{kind = .Diff, term_slot = -1, browser_slot = -1, note_slot = -1, sort_ts = 1}
	ws_set(app.agents[i].id_buf[:], &app.agents[i].id_len, DIFF_AGENT_ID)
	select_agent(app, i)
	agree(t, app, DIFF_AGENT_ID)
	arrive(app, "t-z", "t-a", "t-b")
	agree(t, app, DIFF_AGENT_ID)

	// It goes away: Home.
	agent_row_remove(app, app.active_agent)
	agree(t, app, "home")
	select_agent(app, find_agent_idx_by_id(app, "t-a"))
	arrive(app, "t-b")
	agree(t, app, "home")
}
