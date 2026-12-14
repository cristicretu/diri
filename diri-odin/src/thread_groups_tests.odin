package diri

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
tg_test_setup_app :: proc(app: ^App_State, now: i64) {
	app^ = App_State{}
	store_state_init(&app.client.state)
	app.client.has_state = true
	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara")
	app.groups[0].name_len = 5
	copy(app.groups[0].path_buf[:], "/tmp/anara")
	app.groups[0].path_len = 10
	copy(app.groups[1].name_buf[:], "diri")
	app.groups[1].name_len = 4
	copy(app.groups[1].path_buf[:], "/tmp/diri")
	app.groups[1].path_len = 9

	append(&app.client.state.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/tmp/anara")})
	append(&app.client.state.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})

	add_chat :: proc(app: ^App_State, idx: int, id, title: string, grp: int, ts: i64, host := "") {
		app.agents[idx] = Agent_Thread{
			kind         = .Chat,
			group        = grp,
			term_slot    = -1,
			browser_slot = -1,
			note_slot    = -1,
			sort_ts      = ts,
		}
		app.agents[idx].id_len = copy(app.agents[idx].id_buf[:], id)
		app.agents[idx].title_len = copy(app.agents[idx].title_buf[:], title)
		append(&app.client.state.threads, Store_Thread{
			id         = strings.clone(id),
			group_idx  = grp,
			title      = strings.clone(title),
			host       = strings.clone(host),
			updated_at = ts,
		})
	}

	add_chat(app, 0, "t-anara-1", "Auth migration", 0, now - 60)
	add_chat(app, 1, "t-diri-1", "Release checklist", 1, now - 120)
	add_chat(app, 2, "t-remote-1", "Build worker", 1, now - 180, "forge")
	add_chat(app, 3, "t-anara-2", "Sidebar polish", 0, now - 240)
	app.agent_count = 4
	app.active_agent = 3
}

@(test)
test_thread_groups_crud_pinning_and_cross_project_hints :: proc(t: ^testing.T) {
	now := i64(1_800_000_000)
	app := new(App_State)
	defer {
		store_state_destroy(&app.client.state)
		free(app)
	}
	tg_test_setup_app(app, now)

	// Create two groups across projects and remote host.
	g1 := strings.clone(tg_create(app, "  Release 2.1  ", false, "t-anara-1"), context.temp_allocator)
	testing.expect(t, len(g1) > 0, "group 1 created")
	testing.expect_value(t, tg_count(app), 1)
	testing.expect_value(t, app.client.state.thread_groups[0].name, "Release 2.1")

	// Add thread from a second project + remote host into group 1.
	testing.expect(t, tg_add_thread_id(app, g1, "t-diri-1"))
	testing.expect(t, tg_add_thread_id(app, g1, "t-remote-1"))
	testing.expect(t, !tg_add_thread_id(app, g1, "t-diri-1"), "duplicate add is a no-op")
	testing.expect(t, tg_group_spans_multiple_projects(app, 0), "group spans two projects and a remote host")

	hbuf: [64]u8
	testing.expect_value(t, tg_member_hint(app, 0, hbuf[:]), "anara")
	testing.expect_value(t, tg_member_hint(app, 2, hbuf[:]), "forge · diri")

	// Create second group and pin it: pinned group must sort before unpinned group.
	g2 := strings.clone(tg_create(app, "Auth refactor"), context.temp_allocator)
	testing.expect(t, len(g2) > 0)
	testing.expect(t, tg_toggle_pin(app, g2))

	order: [MAX_THREAD_GROUPS]int
	n := tg_ordered_indices(app, &order)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, app.client.state.thread_groups[order[0]].name, "Auth refactor")
	testing.expect_value(t, app.client.state.thread_groups[order[1]].name, "Release 2.1")

	// Moving a session to g2 removes it from g1 (single-group membership).
	testing.expect(t, tg_add_session(app, g2, 0))
	testing.expect_value(t, tg_for_agent(app, 0), 1)
	testing.expect_value(t, len(app.client.state.thread_groups[0].thread_ids), 2)
	testing.expect_value(t, len(app.client.state.thread_groups[1].thread_ids), 1)
	testing.expect(t, !tg_group_spans_multiple_projects(app, 1), "single local project member does not need hint")

	// Rename group (whitespace-only rejected; trimmed name accepted).
	testing.expect(t, !tg_rename(app, g2, "   "))
	testing.expect(t, tg_rename(app, g2, "  OAuth rollout  "))
	testing.expect_value(t, app.client.state.thread_groups[1].name, "OAuth rollout")

	// Remove from group leaves the session intact in its original project.
	testing.expect(t, tg_remove_session(app, 0))
	testing.expect_value(t, tg_for_agent(app, 0), -1)
	testing.expect_value(t, app.agents[0].group, 0)

	// Layout verifies pinned group renders above unpinned group and above project folders.
	sbg_rebuild(app, now)
	sg := Sidebar_Geom{bounds = Rect{0, 0, 260, 800}, list_vp_r = Rect{0, 40, 260, 760}}
	_ = sbg_layout(app, &sg, 8, 244, 80, 80, 32, 34)
	testing.expect(t, sg.sbg.tg_vis[1] && sg.sbg.tg_vis[0], "both groups laid out")
	testing.expect(t, sg.sbg.tg_hdr_r[1].y < sg.sbg.tg_hdr_r[0].y, "pinned group stays at the top")
	testing.expect(t, sg.sbg.tg_hdr_r[0].y < sg.group_hdr_r[0].y, "unpinned group appears above project folders")

	// Ungroup dissolves the group without closing or deleting member threads.
	testing.expect(t, tg_ungroup(app, g1))
	testing.expect_value(t, tg_count(app), 1)
	testing.expect_value(t, app.agent_count, 4)
	testing.expect_value(t, tg_for_agent(app, 1), -1)
	testing.expect_value(t, tg_for_agent(app, 2), -1)
}

@(test)
test_thread_groups_collapsed_rollup_priority_and_triage :: proc(t: ^testing.T) {
	now := i64(1_800_000_000)
	app := new(App_State)
	defer {
		store_state_destroy(&app.client.state)
		free(app)
	}
	tg_test_setup_app(app, now)

	// Empty group: Idle rollup and 0 active members.
	g_empty := strings.clone(tg_create(app, "Empty group"), context.temp_allocator)
	testing.expect(t, len(g_empty) > 0)
	r0, c0 := tg_compute_rollup(app, 0)
	testing.expect_value(t, r0, Tg_Rollup_Status.Idle)
	testing.expect_value(t, c0, 0)

	// Group with 4 threads to verify strict rollup priority:
	//   Needs_Input (approval / input) > Failed > Working > Unread (done) > Idle
	gid := strings.clone(tg_create(app, "Release 2.1"), context.temp_allocator)
	testing.expect(t, tg_add_thread_id(app, gid, "t-anara-1"))
	testing.expect(t, tg_add_thread_id(app, gid, "t-diri-1"))
	testing.expect(t, tg_add_thread_id(app, gid, "t-remote-1"))
	testing.expect(t, tg_add_thread_id(app, gid, "t-anara-2"))
	testing.expect(t, tg_toggle_collapsed(app, gid))

	// All idle -> Idle
	r, cnt := tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Idle)
	testing.expect_value(t, cnt, 4)

	// Add unread (Completed) -> Unread
	app.agents[3].status_completed_at = now - 10
	app.agents[3].last_viewed_at = now - 100
	app.agents[3].has_reply = true
	r, _ = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Unread)

	// Add working -> Working beats Unread!
	app.agents[2].is_thinking = true
	r, _ = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Working)

	// Add failed -> Failed beats Working!
	app.agents[1].status_failed_at = now - 5
	app.agents[1].last_viewed_at = now - 100
	r, _ = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Failed)

	// Add needs_input / approval -> Needs_Input beats Failed!
	app.agents[0].needs_attention = true
	r, _ = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Needs_Input)

	// Settling the needs_input member drops it from rollup -> falls back to Failed!
	_ = ui_view_put(&app.ui_view, "t-anara-1", Ui_Thread_View{settled_at = now - 1})
	r, cnt = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Failed)
	testing.expect_value(t, cnt, 3)

	// Snoozing the failed member drops it from rollup -> falls back to Working!
	_ = ui_view_put(&app.ui_view, "t-diri-1", Ui_Thread_View{snoozed_until = now + 3600, snoozed_at = now - 1})
	r, cnt = tg_compute_rollup(app, 1)
	testing.expect_value(t, r, Tg_Rollup_Status.Working)
	testing.expect_value(t, cnt, 2)

	// Verify sbg_layout populates collapsed rollup & hidden count on Sbg_Geom.
	sbg_rebuild(app, now)
	sg := Sidebar_Geom{bounds = Rect{0, 0, 260, 800}, list_vp_r = Rect{0, 40, 260, 760}}
	_ = sbg_layout(app, &sg, 8, 244, 80, 80, 32, 34)
	testing.expect_value(t, sg.sbg.tg_rollup[1], Tg_Rollup_Status.Working)
	testing.expect_value(t, sg.sbg.tg_hidden[1], i32(2))
}

@(test)
test_thread_groups_state_json_backward_compat_and_roundtrip :: proc(t: ^testing.T) {
	// 1. Legacy state.json without "thread_groups" must load with zero errors.
	legacy := `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":true,"sounds_on":true,"default_model":"claude-haiku-4-5"},"groups":[{"name":"diri","path":"/tmp/diri"}],"threads":[{"id":"t-1","group_idx":0,"title":"Hello","cwd":"/tmp/diri","model_id":"claude-haiku-4-5","last_provider":"claude","claude_sid":"","codex_sid":"","gemini_sid":"","running":false,"pinned":false,"archived":false,"last_error":"","updated_at":1700000000,"messages":[]}]}`
	loaded_legacy: Store_State
	defer store_state_destroy(&loaded_legacy)
	testing.expect(t, store_state_parse_json(transmute([]u8)legacy, &loaded_legacy))
	testing.expect_value(t, len(loaded_legacy.thread_groups), 0)
	testing.expect_value(t, len(loaded_legacy.threads), 1)

	// Saving a state with no thread groups must not emit a "thread_groups" field.
	sb_empty: strings.Builder
	strings.builder_init(&sb_empty, context.temp_allocator)
	store_state_write_json(&sb_empty, &loaded_legacy)
	testing.expect(t, !strings.contains(strings.to_string(sb_empty), `"thread_groups"`))

	// 2. Full round-trip with thread groups (pinned, collapsed, cross-project member IDs).
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/tmp/anara")})
	append(&s.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})
	_ = store_thread_group_create(&s, "tg-rel", "Release 2.1", true, "t-1")
	_ = store_thread_group_add_member(&s, "tg-rel", "t-2")
	s.thread_groups[0].collapsed = true
	_ = store_thread_group_create(&s, "tg-auth", "Auth refactor", false, "term-9")

	tmp_path := fmt.tprintf("%s/diri_tg_roundtrip_test_%d.json", TEST_TMP, diri_now_unix())
	defer diri_unlink_file(strings.clone_to_cstring(tmp_path, context.temp_allocator))
	testing.expect(t, store_state_save_atomic(tmp_path, &s))

	loaded: Store_State
	defer store_state_destroy(&loaded)
	testing.expect(t, store_state_load(tmp_path, &loaded))
	testing.expect_value(t, len(loaded.thread_groups), 2)
	testing.expect_value(t, loaded.thread_groups[0].id, "tg-rel")
	testing.expect_value(t, loaded.thread_groups[0].name, "Release 2.1")
	testing.expect_value(t, loaded.thread_groups[0].pinned, true)
	testing.expect_value(t, loaded.thread_groups[0].collapsed, true)
	testing.expect_value(t, len(loaded.thread_groups[0].thread_ids), 2)
	testing.expect_value(t, loaded.thread_groups[0].thread_ids[0], "t-1")
	testing.expect_value(t, loaded.thread_groups[0].thread_ids[1], "t-2")
	testing.expect_value(t, loaded.thread_groups[1].id, "tg-auth")
	testing.expect_value(t, loaded.thread_groups[1].pinned, false)
	testing.expect_value(t, loaded.thread_groups[1].collapsed, false)
	testing.expect_value(t, loaded.thread_groups[1].thread_ids[0], "term-9")
}
