package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A menu, a swipe, a press or a drag on one sidebar row while the rows under it change, through the
// real app_frame (headless Metal). Sessions and helpers are sidebar_close_tests.odin's.

// A schedule or the phone starts a session: it lands on top, and every row moves down one.
@(private = "file")
rr_new_session :: proc(id: string) {
	inject_at(&g_app.client.state.threads, 0, Store_Thread{id = strings.clone(id), title = strings.clone("Nightly audit"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0, updated_at = diri_now_unix() + 60})
	g_app.client.roster_version += 1
}

@(private = "file")
rr_close :: proc(id: string) {
	ti := store_find_thread(&g_app.client.state, id)
	store_thread_destroy(&g_app.client.state.threads[ti])
	ordered_remove(&g_app.client.state.threads, ti)
	g_app.client.roster_version += 1
}

@(private = "file")
rr_menu_on :: proc() -> string {
	if !behavior_is_open(&g_app.beh, ID_CONTEXT_MENU) do return ""
	return agent_id(&g_app.agents[g_app.ctx_menu.target_idx])
}

@(test)
test_row_refs_follow_their_session_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/row-refs-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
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
		g_app.sb_swipe, g_app.sb_drag, g_app.ctx_menu = {}, {}, {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.png = ""
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	// 1. The right-click menu acts on the session it was opened on, and closes with it.
	if !sc_reset(t, home) do return
	peer := ac_connect(&g_app.client)
	defer ac_disconnect(&g_app.client, peer)
	x, y := sc_at("s-c")
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(3)
	testing.expect_value(t, rr_menu_on(), "s-c")
	rr_new_session("s-n")
	sc_settle(3)
	testing.expect_value(t, sc_rows(), "nabcdegh") // f folds under "Show more"
	testing.expect_value(t, rr_menu_on(), "s-c")
	rr_close("s-c")
	sc_settle(3)
	testing.expect_value(t, rr_menu_on(), "")
	for g_app.beh.overlay_count > 0 do _, _ = behavior_dismiss_top(&g_app.beh)

	// 2. A swipe settles the row under the finger, not the one that slid into its place.
	sx, sy := sc_at("s-e")
	sc_frame(Event{kind = .Mouse_Move, x = sx, y = sy})
	sc_frame(Event{kind = .Scroll, x = sx, y = sy, key = Key_Code(1), phase = i32(Scroll_Phase.Began)})
	for _ in 0 ..< 10 do sc_frame(Event{kind = .Scroll, x = sx, y = sy, dx = -11, key = Key_Code(1), phase = i32(Scroll_Phase.Changed)})
	rr_new_session("s-m")
	sc_frame()
	sc_frame(Event{kind = .Scroll, x = sx, y = sy, key = Key_Code(1), phase = i32(Scroll_Phase.Ended)})
	sc_settle(40)
	testing.expect(t, sbg_settled_now(&g_app, find_agent_idx_by_id(&g_app, "s-e")), "e was swiped")
	testing.expect(t, !sbg_settled_now(&g_app, find_agent_idx_by_id(&g_app, "s-d")), "d was not")

	// 3. Pressing a row opens it, also when the list moves before the button comes up.
	px, py := sc_at("s-g")
	sc_frame(Event{kind = .Mouse_Move, x = px, y = py})
	sc_frame(Event{kind = .Mouse_Down, x = px, y = py, key = Key_Code(1)})
	rr_new_session("s-l")
	sc_frame()
	sc_frame(Event{kind = .Mouse_Up, x = px, y = py})
	sc_settle(3)
	testing.expect_value(t, sc_open(), "g")

	// 4. A session that arrives during a drag shows once the row is put down, with nothing else to prompt it.
	dx, dy := sc_at("s-b")
	sc_frame(Event{kind = .Mouse_Move, x = dx, y = dy})
	sc_frame(Event{kind = .Mouse_Down, x = dx, y = dy, key = Key_Code(1)})
	for k in 1 ..= 4 do sc_frame(Event{kind = .Mouse_Move, x = dx, y = dy + f32(k) * 2})
	testing.expect(t, sb_drag_active(&g_app.sb_drag))
	rr_new_session("s-k")
	sc_settle(3)
	testing.expect(t, find_agent_idx_by_id(&g_app, "s-k") < 0, "rows hold still under the pointer")
	sc_frame(Event{kind = .Mouse_Move, x = dx, y = dy})
	sc_frame(Event{kind = .Mouse_Up, x = dx, y = dy})
	sc_settle(60)
	testing.expect(t, find_agent_idx_by_id(&g_app, "s-k") >= 0, "and then it shows")
}

// A home @mention opens whatever the daemon makes for it. Another session's news can get here first.
@(test)
test_mention_from_home_opens_its_own_session :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer thread_drafts_destroy(app)
	defer delete(app.pending_newest_known)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent, app.prev_active_agent, app.new_chat_group, app.split_vis.resizing_div = -1, -1, -1, -1
	daemon_client_init(&app.client, "", "", "")
	defer daemon_client_destroy(&app.client)
	peer := ac_connect(&app.client)
	defer ac_disconnect(&app.client, peer)
	state :: proc(threads: string) -> string {
		return fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[],"threads":[%s]}}}}`, threads)
	}
	old := `{"id":"t-old","group_idx":-1,"title":"Older","updated_at":100,"messages":[{"from_user":true,"text":"hi","steps":[]}]}`
	_ = daemon_client_apply_line(&app.client, state(old))
	sync_app_from_daemon(app)
	start_new_chat_home(app)
	_ = field_append_text(&app.composer_field, "@Gemini compare the two parsers", true)
	submit_prompt(app, field_str(&app.composer_field))
	testing.expect(t, strings.contains(ac_drain(peer), `"op":"tag_agent"`), "sent as a tag")

	_ = daemon_client_apply_line(&app.client, state(old)) // a reply landed in the other session
	sync_app_from_daemon(app)
	testing.expect(t, app_active_thread_id(app) != "t-old", "not the session that was on top")

	_ = daemon_client_apply_line(&app.client, state(fmt.tprintf(`{{"id":"t-kid","parent_id":"t-new","group_idx":-1,"title":"k","updated_at":201,"messages":[]}},{{"id":"t-new","group_idx":-1,"title":"n","updated_at":200,"messages":[]}},%s`, old)))
	sync_app_from_daemon(app)
	testing.expect_value(t, app_active_thread_id(app), "t-new")
}
