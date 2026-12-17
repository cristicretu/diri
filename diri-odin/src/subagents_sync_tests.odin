package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_agent_events_persist_and_clear_plan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	td_base, _ := os.temp_dir(context.temp_allocator)
	tmp_dir := fmt.tprintf("%s/diri-ae-persist-%d", strings.trim_right(td_base, "/"), diri_now_unix())
	_ = os.make_directory(tmp_dir)
	tid := "t-ae-persist-1"
	defer {
		g_agent_events_dir_override = ""
		agent_events_clear_thread(tid)
		os.remove_all(tmp_dir)
	}
	g_agent_events_dir_override = tmp_dir
	agent_events_clear_thread(tid)

	todos := make([dynamic]Agent_Todo, 0, 2, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Persist agent events", status = .Completed})
	append(&todos, Agent_Todo{text = "Wire phone sync", active_form = "Wiring phone sync", status = .In_Progress})
	evs := [2]Agent_Event{
		{kind = .Todos, todos = todos},
		{kind = .Plan, tool_use_id = "tu-plan-1", plan = "# Sync Plan\n\n1. Persist sidecar.\n2. Expose on phone API."},
	}
	agent_events_apply(tid, evs[:])

	// Simulate daemon/app restart by clearing in-memory cache.
	agent_events_clear_thread(tid)
	reloaded := agent_events_for_thread(tid)
	testing.expect(t, reloaded != nil, "agent events lazily reloaded from disk")
	if reloaded != nil {
		testing.expect_value(t, len(reloaded.todos), 2)
		testing.expect_value(t, reloaded.todos[0].text, "Persist agent events")
		testing.expect_value(t, reloaded.todos[1].status, Agent_Todo_Status.In_Progress)
		testing.expect_value(t, reloaded.todos[1].active_form, "Wiring phone sync")
		testing.expect_value(t, reloaded.plan, "# Sync Plan\n\n1. Persist sidecar.\n2. Expose on phone API.")
		testing.expect_value(t, reloaded.plan_tool_id, "tu-plan-1")
	}

	// Clearing plan persists cleanly while keeping todos intact.
	agent_events_clear_plan(tid)
	agent_events_clear_thread(tid)
	after := agent_events_for_thread(tid)
	testing.expect(t, after != nil, "todos still reload after plan cleared")
	if after != nil {
		testing.expect_value(t, len(after.todos), 2)
		testing.expect_value(t, after.plan, "")
	}
}

@(test)
test_codex_and_acp_subagents_emit_records :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator() // g_subagents.msgs outlives this test
	defer free_all(context.temp_allocator)
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	// ── Codex collabAgentToolCall + subAgentActivity ─────────────────────────
	append(&d.state.threads, Store_Thread{id = strings.clone("t-cx-sub"), group_idx = -1, running = true})
	th_cx := &d.state.threads[0]
	append(&th_cx.messages, Store_Message{from_user = true, text = strings.clone("audit")})
	append(&th_cx.messages, Store_Message{from_user = false, text = strings.clone("")})

	cx_job := Daemon_Job{thread_id = strings.clone("t-cx-sub"), msg_idx = 1, provider = .Codex, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1}
	cx_job.codex = new(Codex_Run)
	cx_job.codex.phase = .Turn
	cx_job.codex.thought_step = -1
	cx_job.codex.thread_id = strings.clone("cx-t1")
	defer {
		codex_server_run_free(&cx_job)
		delete(cx_job.thread_id)
	}

	codex_server_job_line(&d, &cx_job, `{"method":"item/started","params":{"threadId":"cx-t1","item":{"id":"ca-1","type":"collabAgentToolCall","agent":"researcher","description":"Inspect phone API routes"}}}`)
	codex_server_job_line(&d, &cx_job, `{"method":"item/started","params":{"threadId":"cx-t1","item":{"id":"sa-1","type":"subAgentActivity","parentId":"ca-1","summary":"Read src/phone_api.odin"}}}`)
	codex_server_job_line(&d, &cx_job, `{"method":"item/completed","params":{"threadId":"cx-t1","item":{"id":"ca-1","type":"collabAgentToolCall","status":"completed","durationMs":3400,"output":"Found 12 endpoints in phone_api.odin."}}}`)

	sm_cx := subagents_for(&th_cx.messages[1], "t-cx-sub", 1)
	testing.expect(t, sm_cx != nil && len(sm_cx.rows) == 1, "codex subagent row created")
	if sm_cx != nil && len(sm_cx.rows) == 1 {
		r := &sm_cx.rows[0]
		testing.expect_value(t, r.typ, "researcher")
		testing.expect_value(t, r.desc, "Inspect phone API routes")
		testing.expect_value(t, r.status, Subagent_Status.Done)
		testing.expect_value(t, len(r.children), 1)
		if len(r.children) == 1 do testing.expect_value(t, r.children[0], "Read src/phone_api.odin")
		testing.expect(t, strings.contains(r.report, "12 endpoints"), r.report)
	}

	// ── ACP / Gemini invoke_subagent ─────────────────────────────────────────
	append(&d.state.threads, Store_Thread{id = strings.clone("t-acp-sub"), group_idx = -1, running = true})
	th_acp := &d.state.threads[1]
	append(&th_acp.messages, Store_Message{from_user = true, text = strings.clone("check")})
	append(&th_acp.messages, Store_Message{from_user = false, text = strings.clone("")})

	acp_job := Daemon_Job{thread_id = strings.clone("t-acp-sub"), msg_idx = 1, provider = .Gemini, pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1}
	acp_job.acp = new(Acp_Run)
	acp_job.acp.provider = .Gemini
	acp_job.acp.phase = Acp_Prompt{}
	acp_job.acp.session_id = strings.clone("acp-s1")
	acp_job.acp.thought_step = -1
	defer {
		acp_run_free(&acp_job)
		delete(acp_job.thread_id)
	}

	acp_job_line(&d, &acp_job, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc-sub-1","kind":"other","title":"invoke_subagent","status":"in_progress","rawInput":{"Role":"Codebase Researcher","Prompt":"Survey subagent_dock.odin"}}}}`)
	acp_job_line(&d, &acp_job, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-sub-1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"All subagent rows render via sub_sheet_draw."}}]}}}`)

	sm_acp := subagents_for(&th_acp.messages[1], "t-acp-sub", 1)
	testing.expect(t, sm_acp != nil && len(sm_acp.rows) == 1, "acp subagent row created")
	if sm_acp != nil && len(sm_acp.rows) == 1 {
		r := &sm_acp.rows[0]
		testing.expect_value(t, r.typ, "Codebase Researcher")
		testing.expect_value(t, r.desc, "Survey subagent_dock.odin")
		testing.expect_value(t, r.status, Subagent_Status.Done)
		testing.expect(t, strings.contains(r.report, "sub_sheet_draw"), r.report)
	}
}

@(test)
test_phone_messages_include_tool_details_todos_and_plan :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tid := "t-phone-parity"
	defer {
		tool_details_clear_thread(tid)
		agent_events_clear_thread(tid)
	}

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	append(&d.state.threads, Store_Thread{id = strings.clone(tid), model_id = strings.clone("claude-sonnet-4-6"), group_idx = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("status")})
	m := Store_Message{from_user = false, text = strings.clone("Done.")}
	append(&m.steps, strings.clone("Run odin test src"))
	append(&m.step_meta, Step_Meta{kind = .Command, status = .Done, exit_code = 0, has_exit = true})
	append(&th.messages, m)

	tool_detail_upsert(tid, Tool_Detail{
		msg_idx   = 1,
		step_idx  = 0,
		tool_name = "Bash",
		kind      = .Command,
		status    = .Done,
		command   = "odin test src",
		output    = "Finished 8 tests. All tests were successful.",
		exit_code = 0,
		has_exit  = true,
	}, false)

	todos := make([dynamic]Agent_Todo, 0, 1, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Ship phone parity", status = .In_Progress})
	evs := [2]Agent_Event{
		{kind = .Todos, todos = todos},
		{kind = .Plan, plan = "# Phone Plan\n\nExpose todos and plan."},
	}
	agent_events_apply(tid, evs[:])

	// Verify /api/session/<id>/messages JSON carries detail, todos, and plan.
	js, found := phone_messages_page_json(&d, tid, 10, context.temp_allocator)
	testing.expect(t, found)
	testing.expect(t, strings.contains(js, `"detail":{`), js)
	testing.expect(t, strings.contains(js, `"command":"odin test src"`), js)
	testing.expect(t, strings.contains(js, `"todos":[`), js)
	testing.expect(t, strings.contains(js, `"Ship phone parity"`), js)
	testing.expect(t, strings.contains(js, `"plan":"# Phone Plan`), js)

	// Verify phone_chat_do(.Plan_Dismiss) clears the plan.
	act := Phone_Chat_Do{tid = tid, op = .Plan_Dismiss}
	phone_chat_do(&d, &act)
	testing.expect(t, act.found && act.done, "plan dismiss succeeded")
	ev_after := agent_events_for_thread(tid)
	testing.expect(t, ev_after != nil && len(ev_after.plan) == 0, "plan cleared by phone dismiss")
}

@(test)
test_subagent_inspector_navigation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := Store_Thread{id = strings.clone("t-sub-nav")}
	defer store_thread_destroy(&th)
	m := Store_Message{from_user = false}
	append(&m.steps, subagent_make_record('S', {"s1", "100", "0", "research", "Explore API"}, context.allocator))
	append(&th.messages, m)

	d := &g_sub_dock
	d^ = {}
	d.open = true
	d.sheet_r = Rect{0, 0, 460, 300}
	d.hits[0] = Sub_Dock_Hit{r = Rect{10, 10, 440, 54}, mi = 0, ri = 0}
	d.hit_count = 1

	testing.expect(t, sub_dock_mouse_down(&th, 100, 30), "clicking row opens inspector")
	testing.expect(t, d.inspecting && d.inspect_mi == 0 && d.inspect_ri == 0)

	testing.expect(t, sub_dock_escape(), "first escape returns from inspector to list")
	testing.expect(t, !d.inspecting && d.open)

	testing.expect(t, sub_dock_escape(), "second escape closes sheet")
	testing.expect(t, !d.open)
}

// Headless Metal Retina captures:
//   odin test src ... -define:SUB_SYNC_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=test_subagents_sync_png
SUB_SYNC_PNG_OUT :: #config(SUB_SYNC_PNG_OUT, "")

@(test)
test_subagents_sync_png :: proc(t: ^testing.T) {
	when SUB_SYNC_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	wl_mkdir_all(SUB_SYNC_PNG_OUT)
	home := fmt.aprintf("%s/home", SUB_SYNC_PNG_OUT)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	W, H :: f32(1280), f32(860)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())

	cwd := fmt.tprintf("%s/dirijor", home)
	st := &g_app.client.state
	clear(&st.groups)
	clear(&st.threads)
	append(&st.groups, Store_Group{name = strings.clone("dirijor"), path = strings.clone(cwd)})

	t0 := Store_Thread{
		id         = strings.clone("t-sub-inspect"),
		title      = strings.clone("Multi-provider subagent inspector"),
		group_idx  = 0,
		model_id   = strings.clone("codex-5-4"),
		cwd        = strings.clone(cwd),
		running    = true,
		updated_at = 1_800_000_600,
	}
	append(&t0.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Audit phone API parity and subagent routing across Claude, Codex, and ACP drivers."),
	})
	m0 := Store_Message{
		from_user  = false,
		model_id   = strings.clone("codex-5-4"),
		started_at = 1_800_000_540,
		text       = strings.clone("Coordinating two parallel subagents to inspect the phone sync layer and driver records."),
	}
	append(&m0.steps,
		subagent_make_record('S', {"cx-sub-1", "1800000545", "0", "researcher", "Audit phone_api.odin and agent_events persistence"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Read src/agent_events.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Read src/phone_messages.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Read src/phone_api.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Read src/phone_chat.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Search PHONE_FEATURES"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Search agent_events_for_thread"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Run odin test src -define:ODIN_TEST_NAMES=test_agent_events_parse"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Read src/agent_events_ui.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-1", "", "Search plan_card_visible"}, context.allocator),
		subagent_make_record('R', {"cx-sub-1", "done", "14200", "### Phone API & Persistence Findings\n\n- `agent_events.odin` now persists `todos` and `plan` per thread under `agent-events/<id>.json` with lazy reload.\n- `/api/session/<id>/messages` exposes `detail` on tool steps alongside top-level `todos` and `plan`.\n- `POST /api/session/<id>/plan` supports `approve` and `dismiss` from mobile."}, context.allocator),
		subagent_make_record('S', {"cx-sub-2", "1800000560", "0", "verifier", "Check Codex collabAgentToolCall and ACP invoke_subagent"}, context.allocator),
		subagent_make_record('C', {"cx-sub-2", "", "Read src/codex_server.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-2", "", "Read src/acp_driver.odin"}, context.allocator),
		subagent_make_record('C', {"cx-sub-2", "", "Run odin check src -target:linux_amd64 -no-entry-point"}, context.allocator),
	)
	append(&t0.messages, m0)
	append(&st.threads, t0)

	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	select_agent(&g_app, 0)

	render_shot :: proc(t: ^testing.T, quads: [^]Quad, qcap: i32, name: string, dark: bool) {
		g_app.dark_mode = dark
		qc: i32
		bg: [4]f32
		dk: bool
		ime: [4]f32
		for _ in 0 ..< 8 {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, W, H, 1.0 / 60.0, quads, qcap, &qc, &bg, &dk, &ime)
		}
		bg[3] = 1
		path := fmt.tprintf("%s/%s.png", SUB_SYNC_PNG_OUT, name)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, W, H, &bg[0]), path)
	}

	// Open sheet in list mode first (with "1 done" expanded so both Codex subagents show).
	render_shot(t, quads, qcap, "00-prime", true)
	g_sub_dock.open = true
	g_sub_dock.open_t = 1
	g_sub_dock.src_mi = -1
	g_sub_dock.done_open = true
	g_sub_dock.inspecting = false
	render_shot(t, quads, qcap, "01-subagent-sheet-list-dark", true)
	render_shot(t, quads, qcap, "02-subagent-sheet-list-light", false)

	// Switch to full in-sheet Subagent Detail Inspector for cx-sub-1 (9 steps + full markdown report!).
	g_sub_dock.inspecting = true
	g_sub_dock.inspect_mi = 1
	g_sub_dock.inspect_ri = 0
	g_sub_dock.scroll.offset = 0
	render_shot(t, quads, qcap, "03-subagent-detail-inspector-dark", true)
	render_shot(t, quads, qcap, "04-subagent-detail-inspector-light", false)
}
