package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-tool-ui OUT [1x]`:
// Renders dark & light full-app Retina screenshots of the structured tool inspector,
// live todo checklist, proposed plan card, native Mermaid diagrams, <details> blocks,
// interleaved markdown narration, live-streaming scrollable drawers, and inline tool images.
//   01-tools-inspector-dark.png
//   02-tools-inspector-light.png
//   03-todos-plan-mermaid-dark.png
//   04-todos-plan-mermaid-light.png
//   05-live-interleaved-images-dark.png
//   06-live-interleaved-images-light.png

@(private = "file")
Tur :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
tur: Tur

@(private = "file")
tur_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), tur.w, tur.h, dt, tur.quads, tur.cap, &tur.qc, &tur.bg, &dark, &ime)
}

@(private = "file")
tur_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", tur.out, name)
	bg := tur.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), tur.qc, tur.w, tur.h, &bg[0]) {
		fmt.eprintln("render-tool-ui failed:", path)
	}
}

@(private = "file")
tur_seed_threads :: proc(cwd: string) {
	st := &g_app.client.state
	clear(&st.groups)
	clear(&st.threads)
	append(&st.groups, Store_Group{name = strings.clone("dirijor"), path = strings.clone(cwd)})

	// ── Thread 0: Rich structured tools + expanded drawers ───────────────────
	t0 := Store_Thread{
		id          = strings.clone("t-tools-demo"),
		title       = strings.clone("Structured tool inspector & diff drawers"),
		group_idx   = 0,
		model_id    = strings.clone("claude-sonnet-4-6"),
		cwd         = strings.clone(cwd),
		updated_at  = 1_800_000_200,
	}
	append(&t0.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Fix the failed tool_result routing and add inline diff drawers to the work log."),
	})
	m0 := Store_Message{
		from_user          = false,
		model_id           = strings.clone("claude-sonnet-4-6"),
		started_at         = 1_800_000_180,
		worked_secs        = 42,
		steps_user_toggled = true,
		steps_expanded     = true,
		text               = strings.clone("Fixed the Claude `tool_result` short-circuit in `src/subagents.odin` and wired inline syntax-highlighted diffs, command output wells, and search match highlights directly into `src/work_log.odin`."),
	}
	append(&m0.steps,
		strings.clone("Check subagent_route_claude before parsing normal tool results"),
		strings.clone("Search tool_result in src/subagents.odin"),
		strings.clone("Edited src/subagents.odin"),
		strings.clone("Run odin test src -define:ODIN_TEST_NAMES=test_claude_stream"),
	)
	append(&m0.step_meta,
		Step_Meta{kind = .Thinking, status = .Done},
		Step_Meta{kind = .Search, status = .Done},
		Step_Meta{kind = .Edit, add = 3, del = 2, status = .Done},
		Step_Meta{kind = .Command, status = .Failed, exit_code = 1, has_exit = true},
	)
	append(&t0.messages, m0)
	append(&st.threads, t0)

	tool_detail_upsert("t-tools-demo", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 0,
		tool_name = "Thinking",
		kind      = .Thinking,
		status    = .Done,
		output    = "subagent_route_claude returns true for every failed user tool_result, which drops non-subagent Bash errors before parse_provider_stream_line can record them. Returning false preserves subagent error handling while letting tool_results populate normally.",
	}, false)
	tool_detail_upsert("t-tools-demo", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 1,
		tool_name = "Grep",
		kind      = .Search,
		status    = .Done,
		pattern   = "tool_result",
		file_path = fmt.tprintf("%s/src/subagents.odin", cwd),
		output    = "src/subagents.odin:147: if json_obj_str(cobj, \"type\", \"\") == \"tool_result\" {\nsrc/subagents.odin:181: if is_err { // failed tool_result\nsrc/agent_runner.odin:621: if json_obj_str(cobj, \"type\", \"\") != \"tool_result\" do continue",
	}, false)
	tool_detail_upsert("t-tools-demo", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 2,
		tool_name = "Edit",
		kind      = .Edit,
		status    = .Done,
		file_path = fmt.tprintf("%s/src/subagents.odin", cwd),
		add       = 3,
		del       = 2,
		old_text  = "if is_err {\n\ttxt := \"\"\n\tif cv, ok := res[\"content\"]; ok do txt = sub_json_text(cv, allocator)\n\tev.subagent_only = true\n\tev.subagent_result = subagent_make_record('R', {tid, \"failed\", \"0\", txt}, allocator)\n\treturn true\n}",
		new_text  = "if is_err {\n\ttxt := \"\"\n\tif cv, ok := res[\"content\"]; ok do txt = sub_json_text(cv, allocator)\n\t// Fall through so normal tool_result output and exit codes are also recorded.\n\tev.subagent_result = subagent_make_record('R', {tid, \"failed\", \"0\", txt}, allocator)\n\treturn false\n}",
	}, false)
	tool_detail_upsert("t-tools-demo", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 3,
		tool_name = "Bash",
		kind      = .Command,
		status    = .Failed,
		command   = "odin test src -o:minimal -define:ODIN_TEST_NAMES=test_claude_stream_rich_tool_use_result_and_thinking",
		output    = "[INFO ] Starting test runner with 9 threads.\n[ERROR] [tool_ui_tests.odin:142] expected evr.tool_result_count to be 1, got 0\nFinished 1 test in 0.9ms. 1 test failed.",
		exit_code = 1,
		has_exit  = true,
	}, false)

	// Pre-open the Thinking, Search, Edit, and Failed Bash drawers for the visual capture!
	sm0 := sub_slot(subagent_msg_key("t-tools-demo", 1), true)
	clear(&sm0.open_steps)
	append(&sm0.open_steps, 1, 2, 3)
	sm0.rev += 1

	// ── Thread 1: Mermaid diagrams, <details>, Proposed Plan Card & Live Todos ─
	t1 := Store_Thread{
		id          = strings.clone("t-plan-mermaid"),
		title       = strings.clone("Architecture plan, Mermaid & live tasks"),
		group_idx   = 0,
		model_id    = strings.clone("claude-opus-4-6"),
		cwd         = strings.clone(cwd),
		running     = true,
		updated_at  = 1_800_000_100,
	}
	append(&t1.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Map out how tool details stream from the daemon to Metal and propose the rollout plan."),
	})
	append(&t1.messages, Store_Message{
		from_user  = false,
		model_id   = strings.clone("claude-opus-4-6"),
		started_at = 1_800_000_090,
		text       = strings.clone("Here is the data flow from provider streams to the inline inspector:\n\n```mermaid\nflowchart LR\n  A[Provider JSON] --> B{Tool Kind}\n  B -->|Bash| C(Output Well)\n  B -->|Edit| D[Inline Diff]\n  B -.->|Grep| E(Match Spans)\n```\n\n<details open>\n<summary>Sidecar storage budget</summary>\nEach thread persists at most **256** tool records under `tool-details/<thread>.json` with outputs tail-capped at **32 KiB**, keeping `state.json` fast.\n</details>"),
	})
	append(&st.threads, t1)

	todos := make([dynamic]Agent_Todo, 0, 4, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Persist sidecar tool-detail store", status = .Completed})
	append(&todos, Agent_Todo{text = "Capture Claude, Codex, and ACP tool payloads", status = .Completed})
	append(&todos, Agent_Todo{text = "Render inline diff and output drawers", active_form = "Rendering inline diff and output drawers", status = .In_Progress})
	append(&todos, Agent_Todo{text = "Verify dark and light Retina screenshots", status = .Pending})
	evs := [2]Agent_Event{
		{kind = .Todos, todos = todos},
		{kind = .Plan, plan = "# Rollout Plan\n\n1. Stream `tool_detail` events additively alongside `step`.\n2. Keep `state.json` backwards-compatible with existing sessions.\n3. Render live task progress and plan approval natively in Metal."},
	}
	agent_events_apply("t-plan-mermaid", evs[:])

	// ── Thread 2: Interleaved rich markdown, inline tool screenshot & live streaming Bash ──
	t2 := Store_Thread{
		id          = strings.clone("t-live-interleaved"),
		title       = strings.clone("Live streaming tools, interleaved notes & screenshots"),
		group_idx   = 0,
		model_id    = strings.clone("claude-sonnet-4-6"),
		cwd         = strings.clone(cwd),
		running     = true,
		updated_at  = 1_800_000_300,
	}
	append(&t2.messages, Store_Message{
		from_user = true,
		text      = strings.clone("Inspect the rendered tool capture, summarize the layout check, and run the full Odin test suite."),
	})
	m2 := Store_Message{
		from_user          = false,
		model_id           = strings.clone("claude-sonnet-4-6"),
		started_at         = 1_800_000_260,
		steps_user_toggled = true,
		steps_expanded     = true,
		text               = strings.clone(""),
	}
	append(&m2.steps,
		strings.clone("Read capture/01-tools-inspector-dark.png"),
		strings.clone("Checked the dark-mode screenshot before running the test suite."),
		strings.clone("Run odin test src -o:minimal"),
	)
	append(&m2.step_meta,
		Step_Meta{kind = .Read, status = .Done},
		Step_Meta{kind = .Narration},
		Step_Meta{kind = .Command, status = .Running},
	)
	append(&t2.messages, m2)
	append(&st.threads, t2)

	shot_path := fmt.tprintf("%s/01-tools-inspector-dark.png", tur.out)
	imgs2 := make([dynamic]string, 0, 1, context.temp_allocator)
	append(&imgs2, shot_path)
	tool_detail_upsert("t-live-interleaved", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 0,
		tool_name = "Read",
		kind      = .Read,
		status    = .Done,
		file_path = shot_path,
		output    = "PNG 2560x1720 · captured dark theme inspector",
		images    = imgs2,
	}, false)
	tool_detail_upsert("t-live-interleaved", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 1,
		tool_name = "Narration",
		kind      = .Narration,
		status    = .Done,
		output    = "Checked the dark-mode screenshot in `src/tool_inspector.odin` before running the suite:\n\n- Inline diff gutters align with the file header and **Changes** jumps directly to `src/subagents.odin`.\n- Running commands now stay visible in the log with an auto-following scroll viewport.",
	}, false)
	sb2 := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 26 {
		fmt.sbprintf(&sb2, "[%02d/26] PASS diri.test_tool_drawer_case_%02d (0.%dms)\n", i, i, (i % 7) + 1)
	}
	strings.write_string(&sb2, "[27/32] Running diri.test_live_running_step_stays_visible_and_drawer_scrolls ...")
	tool_detail_upsert("t-live-interleaved", Tool_Detail{
		msg_idx   = 1,
		step_idx  = 2,
		tool_name = "Bash",
		kind      = .Command,
		status    = .Running,
		command   = "odin test src -o:minimal -minimum-os-version:14.0",
		output    = strings.to_string(sb2),
	}, false)
	sm2 := sub_slot(subagent_msg_key("t-live-interleaved", 1), true)
	clear(&sm2.open_steps)
	append(&sm2.open_steps, 0, 2)
	sm2.rev += 1

	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
}

tool_ui_render_main :: proc(args: []string) -> int {
	out := len(args) > 0 ? args[0] : "/tmp/diri-tool-ui-shots"
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	tur.w, tur.h = 1280, 860
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-tool-ui: Metal unavailable")
		return 1
	}
	tur.quads = diri_os_headless_quad_buf(&tur.cap)
	tur.out = out
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	tur_seed_threads(fmt.tprintf("%s/dirijor", home))
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)

	// 1 & 2: Tools inspector (Dark + Light)
	select_agent(&g_app, 0)
	g_app.dark_mode = true
	g_app.chat_scroll.offset = 0
	for _ in 0 ..< 6 do tur_frame(nil, 1.0 / 60.0)
	tur_png("01-tools-inspector-dark")

	g_app.dark_mode = false
	for _ in 0 ..< 4 do tur_frame(nil, 1.0 / 60.0)
	tur_png("02-tools-inspector-light")

	// 3 & 4: Mermaid + <details> + Proposed Plan Card + Expanded Live Todo Checklist (Dark + Light)
	if g_app.agent_count > 1 do select_agent(&g_app, 1)
	g_app.dark_mode = true
	g_app.chat_scroll.offset = 0
	// First frame binds g_ae_ui to thread 1; then expand the live Todo checklist so it shows open.
	tur_frame(nil, 1.0 / 60.0)
	g_ae_ui.todo_expanded = true
	g_ae_ui.todo_user_set = true
	for _ in 0 ..< 5 do tur_frame(nil, 1.0 / 60.0)
	tur_png("03-todos-plan-mermaid-dark")

	g_app.dark_mode = false
	for _ in 0 ..< 4 do tur_frame(nil, 1.0 / 60.0)
	tur_png("04-todos-plan-mermaid-light")

	// 5 & 6: Interleaved rich markdown, inline tool screenshot & live streaming scrollable Bash (Dark + Light)
	if g_app.agent_count > 2 do select_agent(&g_app, 2)
	g_app.dark_mode = true
	g_app.chat_scroll.offset = 0
	for _ in 0 ..< 8 do tur_frame(nil, 1.0 / 60.0)
	tur_png("05-live-interleaved-images-dark")

	g_app.dark_mode = false
	for _ in 0 ..< 5 do tur_frame(nil, 1.0 / 60.0)
	tur_png("06-live-interleaved-images-light")

	return 0
}
