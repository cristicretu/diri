package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
g_popout_test_mu: sync.Mutex

@(private = "file")
Popout_Mock :: struct {
	supported:     bool,
	next_id:       i32,
	open_calls:    int,
	close_calls:   int,
	focus_calls:   int,
	last_focused:  i32,
	last_closed:   i32,
}

@(private = "file")
g_pop_mock: Popout_Mock

@(private = "file")
mock_pop_supported :: proc() -> bool { return g_pop_mock.supported }

@(private = "file")
mock_pop_open :: proc(title: string, w, h: i32) -> i32 {
	if !g_pop_mock.supported do return -1
	g_pop_mock.open_calls += 1
	g_pop_mock.next_id += 1
	return g_pop_mock.next_id
}

@(private = "file")
mock_pop_close :: proc(win_id: i32) {
	g_pop_mock.close_calls += 1
	g_pop_mock.last_closed = win_id
}

@(private = "file")
mock_pop_focus :: proc(win_id: i32) {
	g_pop_mock.focus_calls += 1
	g_pop_mock.last_focused = win_id
}

@(private = "file")
mock_pop_set_title :: proc(win_id: i32, title: string) {}

@(private = "file")
popout_test_install_mock :: proc(supported := true) {
	g_popout = {}
	g_popout.callbacks_init = true // never touch Cocoa callbacks in unit tests
	g_pop_mock = Popout_Mock{supported = supported, next_id = 100}
	g_popout.ops = Popout_Ops{
		supported = mock_pop_supported,
		open      = mock_pop_open,
		close     = mock_pop_close,
		focus     = mock_pop_focus,
		set_title = mock_pop_set_title,
	}
}

@(private = "file")
popout_test_make_app :: proc(app: ^App_State, now: i64) {
	app^ = App_State{}
	store_state_init(&app.client.state)
	app.client.has_state = true
	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara")
	app.groups[0].name_len = 5
	copy(app.groups[1].name_buf[:], "diri")
	app.groups[1].name_len = 4

	add_sess :: proc(app: ^App_State, idx: int, id, title: string, kind: Session_Kind, grp: int, ts: i64) {
		app.agents[idx] = Agent_Thread{
			kind         = kind,
			group        = grp,
			term_slot    = -1,
			browser_slot = -1,
			note_slot    = -1,
			sort_ts      = ts,
		}
		app.agents[idx].id_len = copy(app.agents[idx].id_buf[:], id)
		app.agents[idx].title_len = copy(app.agents[idx].title_buf[:], title)
		if kind == .Chat {
			append(&app.client.state.threads, Store_Thread{
				id         = strings.clone(id),
				group_idx  = grp,
				title      = strings.clone(title),
				updated_at = ts,
			})
		}
	}

	add_sess(app, 0, "t-chat-a", "Feature A", .Chat, 0, now - 10)
	add_sess(app, 1, "t-chat-b", "Feature B", .Chat, 0, now - 20)
	add_sess(app, 2, "t-chat-c", "Other repo", .Chat, 1, now - 30)
	app.agent_count = 3
	app.active_agent = 0
}

@(test)
test_popout_state_machine_focus_return_and_fallback :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_popout_test_mu)
	defer sync.mutex_unlock(&g_popout_test_mu)
	now := i64(1_800_000_000)
	popout_test_install_mock(true)
	defer g_popout = {}

	app := new(App_State)
	defer {
		store_state_destroy(&app.client.state)
		free(app)
	}
	popout_test_make_app(app, now)

	// Mark active thread as live/running to verify popping out & closing never stops it.
	app.agents[0].is_thinking = true
	agent_push_custom_msg(&app.agents[0], true, "Run tests")

	// 1. Pop out active thread (index 0, group 0) -> main window falls back to same-project thread (index 1).
	testing.expect(t, popout_open_agent(app, 0))
	testing.expect_value(t, popout_count(), 1)
	testing.expect(t, popout_is_open("t-chat-a"))
	testing.expect_value(t, g_pop_mock.open_calls, 1)
	testing.expect_value(t, app.active_agent, 1)
	testing.expect(t, app.agents[0].is_thinking, "popping out does not stop the running agent")

	// 2. Popping out or clicking the same thread again focuses its existing window (no duplicate window!).
	testing.expect(t, popout_open_agent(app, 0))
	testing.expect_value(t, popout_count(), 1)
	testing.expect_value(t, g_pop_mock.open_calls, 1)
	testing.expect_value(t, g_pop_mock.focus_calls, 1)
	testing.expect_value(t, g_pop_mock.last_focused, i32(101))

	testing.expect(t, popout_handle_sidebar_click(app, 0), "sidebar click focuses pop-out")
	testing.expect_value(t, g_pop_mock.focus_calls, 2)
	testing.expect_value(t, app.active_agent, 1)

	// 3. Pop out index 1 (last remaining thread in group 0) -> main window falls back to group 1 (index 2).
	testing.expect(t, popout_open_agent(app, 1))
	testing.expect_value(t, popout_count(), 2)
	testing.expect_value(t, app.active_agent, 2)

	// 4. Pop out index 2 (last remaining thread overall) -> main window falls back to Home (-1).
	testing.expect(t, popout_open_agent(app, 2))
	testing.expect_value(t, popout_count(), 3)
	testing.expect_value(t, app.active_agent, -1)

	// 5. Closing a pop-out window via OS close returns the thread cleanly without stopping it,
	//    and because main window was on Home (-1), selects the returned thread.
	popout_on_window_closed(app, 101)
	testing.expect_value(t, popout_count(), 2)
	testing.expect(t, !popout_is_open("t-chat-a"))
	testing.expect_value(t, app.active_agent, 0)
	testing.expect(t, app.agents[0].is_thinking, "closing pop-out preserves live running session")
	testing.expect_value(t, app.agents[0].msg_count, 1)

	// 6. Explicit "Return to main window" closes window 102 and selects thread 1 in main window.
	testing.expect(t, popout_return_agent(app, 1, true))
	testing.expect_value(t, popout_count(), 1)
	testing.expect_value(t, g_pop_mock.close_calls, 1)
	testing.expect_value(t, g_pop_mock.last_closed, i32(102))
	testing.expect_value(t, app.active_agent, 1)

	// 7. Deleting a popped-out session closes its pop-out cleanly.
	popout_on_agent_deleted("t-chat-c")
	testing.expect_value(t, popout_count(), 0)
	testing.expect_value(t, g_pop_mock.last_closed, i32(103))
}

@(test)
test_popout_unsupported_platform_hides_controls :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_popout_test_mu)
	defer sync.mutex_unlock(&g_popout_test_mu)
	now := i64(1_800_000_000)
	popout_test_install_mock(false)
	defer g_popout = {}

	app := new(App_State)
	defer {
		store_state_destroy(&app.client.state)
		free(app)
	}
	popout_test_make_app(app, now)

	testing.expect(t, !popout_supported())
	testing.expect(t, !popout_can_pop_agent(app, 0))
	testing.expect(t, !popout_open_agent(app, 0))
	testing.expect_value(t, popout_count(), 0)

	// Context menu must NOT show "Pop out into window" on unsupported platforms.
	app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = 0}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(app, &items)
	for i in 0 ..< n {
		testing.expect(t, items[i].action != .Popout_Session, "unsupported platform hides pop-out menu item")
	}

	// ⌘K palette must NOT show pop-out commands on unsupported platforms.
	cmds: [48]Cmd_Entry
	cn := popout_cmd_append(app, "", &cmds, 0)
	testing.expect_value(t, cn, 0)
}

// Opt-in 2x headless Metal visual captures for PR review:
//   DIRI_PR4_PNG_DIR=/tmp/pr4-shots odin test src -define:ODIN_TEST_NAMES=diri.test_pr4_visual_screenshots ...
@(test)
test_pr4_visual_screenshots :: proc(t: ^testing.T) {
	out_dir, has_out := os.lookup_env("DIRI_PR4_PNG_DIR", context.allocator)
	if !has_out || len(out_dir) == 0 {
		if has_out do delete(out_dir)
		return
	}
	defer delete(out_dir)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_popout_test_mu)
	defer sync.mutex_unlock(&g_popout_test_mu)
	context.allocator = runtime.default_allocator()

	_ = os.make_directory_all(out_dir)
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	tmp_home := fmt.aprintf("%s/diri-pr4-vis-%d", TEST_TMP, os.get_pid())
	defer {
		wl_remove_tree(tmp_home)
		delete(tmp_home)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", tmp_home))
	os.set_env("HOME", tmp_home)

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	if !testing.expect(t, quads != nil && qcap > 0, "headless quad buffer") do return

	popout_test_install_mock(true)
	defer {
		g_popout = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		field_clear(&g_app.composer_field)
	}

	now := diri_now_unix()
	app_init()
	store_state_destroy(&g_app.client.state)
	store_state_init(&g_app.client.state)
	g_app.client.has_state = true
	g_app.onboarding.active = false
	g_app.onboarding_completed = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = Spring{value = 1.0, target = 1.0}
	g_app.sidebar_width = 256.0

	append(&g_app.client.state.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/tmp/anara")})
	append(&g_app.client.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})
	append(&g_app.client.state.groups, Store_Group{name = strings.clone("docs"), path = strings.clone("/tmp/docs")})

	add_thread :: proc(id, title: string, gidx: int, ts: i64, host := "", u_text := "", a_text := "") {
		th := Store_Thread{
			id            = strings.clone(id),
			group_idx     = gidx,
			title         = strings.clone(title),
			cwd           = strings.clone(gidx == 0 ? "/tmp/anara" : (gidx == 1 ? "/tmp/diri" : "/tmp/docs")),
			model_id      = strings.clone("claude-sonnet-4-5"),
			last_provider = strings.clone("claude"),
			host          = strings.clone(host),
			updated_at    = ts,
		}
		if len(u_text) > 0 {
			append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-sonnet-4-5"), text = strings.clone(u_text), started_at = ts - 30})
		}
		if len(a_text) > 0 {
			append(&th.messages, Store_Message{from_user = false, model_id = strings.clone("claude-sonnet-4-5"), text = strings.clone(a_text), started_at = ts - 20, worked_secs = 14})
		}
		append(&g_app.client.state.threads, th)
	}

	add_thread("t-rel-1", "OAuth token rotation", 0, now - 120, "",
		"Check whether refresh tokens rotate cleanly across both web and desktop clients.",
		"I audited the refresh path in `src/auth/refresh.ts` and verified both clients share the same single-use rotation window.\n\n```ts\nexport async function rotateRefreshToken(tokenId: string) {\n  return db.transaction(tx => tx.tokens.rotate(tokenId))\n}\n```\n\nAll 42 auth tests pass with no grace-window race conditions.")
	add_thread("t-rel-2", "Packaging release notes", 1, now - 300, "",
		"Draft the release notes for Diri 2.1.",
		"Summarized the pop-out window transport and cross-project thread groups in `CHANGELOG.md`.")
	add_thread("t-rel-3", "Linux build worker", 1, now - 480, "forge",
		"Verify the Linux build archive on forge.",
		"Build finished cleanly on `forge` (x86_64) with zero warnings.")
	add_thread("t-inc-1", "Retry storm on webhook queue", 0, now - 600, "")
	add_thread("t-inc-2", "Inspect worker memory spike", 1, now - 720, "")
	add_thread("t-doc-1", "Update keyboard shortcuts page", 2, now - 900, "")
	add_thread("t-scr-1", "Explore sidebar spacing", 1, now - 1500, "")
	add_thread("t-prj-1", "Fix PDF citation highlight", 0, now - 1800, "")
	add_thread("t-prj-2", "Trim startup font atlas cost", 1, now - 2400, "")

	// Create cross-project thread groups
	_ = store_thread_group_create(&g_app.client.state, "tg-rel", "Release 2.1", true, "t-rel-1")
	_ = store_thread_group_add_member(&g_app.client.state, "tg-rel", "t-rel-2")
	_ = store_thread_group_add_member(&g_app.client.state, "tg-rel", "t-rel-3")

	_ = store_thread_group_create(&g_app.client.state, "tg-inc", "Incident triage", false, "t-inc-1")
	_ = store_thread_group_add_member(&g_app.client.state, "tg-inc", "t-inc-2")
	g_app.client.state.thread_groups[1].collapsed = true

	_ = store_thread_group_create(&g_app.client.state, "tg-doc", "Docs refresh", false, "t-doc-1")
	g_app.client.state.thread_groups[2].collapsed = true

	_ = store_thread_group_create(&g_app.client.state, "tg-scr", "Scratchpad", false, "t-scr-1")
	g_app.client.state.thread_groups[3].collapsed = true

	sync_app_from_daemon(&g_app)
	select_agent(&g_app, 0)

	arm_statuses :: proc(now: i64) {
		if i := find_agent_idx_by_id(&g_app, "t-rel-2"); i >= 0 {
			g_app.agents[i].needs_attention = true
		}
		if i := find_agent_idx_by_id(&g_app, "t-inc-1"); i >= 0 {
			g_app.agents[i].status_failed_at = now - 30
			g_app.agents[i].last_viewed_at = now - 300
		}
		if i := find_agent_idx_by_id(&g_app, "t-doc-1"); i >= 0 {
			g_app.agents[i].status_completed_at = now - 20
			g_app.agents[i].last_viewed_at = now - 300
			g_app.agents[i].has_reply = true
		}
	}

	render_main_png :: proc(t: ^testing.T, out_dir, name: string, w, h: f32, quads: [^]Quad, qcap: i32) {
		name_owned := strings.clone(name)
		defer delete(name_owned)
		qc: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		sbg_mark_dirty(&g_app, false)
		for _ in 0 ..< 4 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, w, h, 1.0 / 60.0, quads, qcap, &qc, &bg, &dark, &ime)
		}
		bg[3] = 1.0
		ok := diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", out_dir, name_owned), qc, w, h, &bg[0])
		testing.expect(t, ok, "render main png")
	}

	render_popout_png :: proc(t: ^testing.T, out_dir, name: string, win_id: i32, w, h: f32, quads: [^]Quad, qcap: i32) {
		name_owned := strings.clone(name)
		defer delete(name_owned)
		qc: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		for _ in 0 ..< 2 {
			_ = popout_frame_cb(win_id, nil, 0, w, h, 1.0 / 60.0, quads, qcap, &qc, &bg, &dark, &ime)
		}
		bg[3] = 1.0
		ok := diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", out_dir, name_owned), qc, w, h, &bg[0])
		testing.expect(t, ok, "render popout png")
	}

	themes := [2]struct { dark: bool, tag: string }{{true, "dark"}, {false, "light"}}
	for thm in themes {
		g_app.dark_mode = thm.dark
		g_app.client.state.prefs.dark_mode = thm.dark
		arm_statuses(now)

		// 1. Expanded pinned cross-project thread group + collapsed groups underneath
		g_app.client.state.thread_groups[0].collapsed = false
		g_app.client.state.thread_groups[1].collapsed = true
		g_app.client.state.thread_groups[2].collapsed = true
		g_app.client.state.thread_groups[3].collapsed = true
		select_agent(&g_app, 0)
		render_main_png(t, out_dir, thm.dark ? "thread-groups-expanded-dark" : "thread-groups-expanded-light", 1120, 700, quads, qcap)

		// 2. All thread groups collapsed showing urgent status rollup priority (Needs input / Failed / Unread / Idle)
		g_app.client.state.thread_groups[0].collapsed = true
		render_main_png(t, out_dir, thm.dark ? "thread-groups-collapsed-rollup-dark" : "thread-groups-collapsed-rollup-light", 1120, 700, quads, qcap)

		// 3. Pop-out standalone window + Main window placeholder ("Open in another window" / "Bring back here")
		g_app.client.state.thread_groups[0].collapsed = false
		testing.expect(t, popout_open_agent(&g_app, 0))
		slot := popout_find_by_thread("t-rel-1")
		testing.expect(t, slot >= 0)
		if slot >= 0 {
			wid := g_popout.entries[slot].win_id
			render_popout_png(t, out_dir, thm.dark ? "popout-window-dark" : "popout-window-light", wid, 860, 640, quads, qcap)
			// Select the popped-out thread directly in main window to showcase the minimal placeholder state
			arm_statuses(now)
			g_app.active_agent = 0
			render_main_png(t, out_dir, thm.dark ? "popout-main-placeholder-dark" : "popout-main-placeholder-light", 1120, 700, quads, qcap)
			_ = popout_return_thread(&g_app, "t-rel-1", true)
		}
	}
}
