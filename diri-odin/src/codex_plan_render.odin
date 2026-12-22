package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-codex-plan OUT [1x]`:
// Dark and light full-app Retina screenshots of a Codex chat in Plan mode (codex_server.odin):
//   01-writing-{dark,light}.png   the plan streaming into the plan card, nothing to approve yet
//   02-ready-{dark,light}.png     the finished plan with "Approve and implement"
//   03-approved-{dark,light}.png  approved: out of Plan mode, the plan kept as a step, the work running
//   04-tasks-{dark,light}.png     the same, with the task list above the composer opened

@(private = "file")
Cpr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
cpr: Cpr

CPR_TID :: "t-codex-plan"

CPR_PLAN :: `# Fix the sum in calc.py

1. Change ` + "`add(a, b)`" + ` to return ` + "`a + b`" + ` instead of ` + "`a - b`" + `.
2. Add ` + "`tests/test_calc.py`" + ` with positive, negative and zero inputs.
3. Run ` + "`python -m pytest tests`" + ` and fix anything it finds.

The change touches only ` + "`calc.py`" + ` and the new test file.`

@(private = "file")
cpr_frames :: proc(n: int) {
	for _ in 0 ..< n {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, cpr.w, cpr.h, 1.0 / 60.0, cpr.quads, cpr.cap, &cpr.qc, &cpr.bg, &dark, &ime)
	}
}

@(private = "file")
cpr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", cpr.out, name)
	bg := cpr.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), cpr.qc, cpr.w, cpr.h, &bg[0]) {
		fmt.eprintln("render-codex-plan failed:", path)
	}
}

@(private = "file")
cpr_both :: proc(name: string) {
	g_app.dark_mode = true
	g_app.chat_scroll.offset = 0
	cpr_frames(90)
	cpr_png(fmt.tprintf("%s-dark", name))
	g_app.dark_mode = false
	cpr_frames(60)
	cpr_png(fmt.tprintf("%s-light", name))
}

@(private = "file")
cpr_plan :: proc(text: string, live: bool) {
	evs := [1]Agent_Event{{kind = .Plan, tool_use_id = "p1", plan = text, plan_live = live}}
	agent_events_apply(CPR_TID, evs[:])
}

@(private = "file")
cpr_seed :: proc(cwd: string) {
	st := &g_app.client.state
	clear(&st.groups)
	clear(&st.threads)
	append(&st.groups, Store_Group{name = strings.clone("calc"), path = strings.clone(cwd)})
	th := Store_Thread{
		id         = strings.clone(CPR_TID),
		title      = strings.clone("Fix the sum in calc.py"),
		group_idx  = 0,
		model_id   = strings.clone(CODEX_DEFAULT_MODEL_ID),
		cwd        = strings.clone(cwd),
		running    = true,
		perm_mode  = .Plan,
		updated_at = 1_800_000_100,
	}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("add() in calc.py returns the wrong number. Plan the fix.")})
	m := Store_Message{model_id = strings.clone(CODEX_DEFAULT_MODEL_ID), started_at = 1_800_000_090, text = strings.clone("")}
	append(&m.steps, strings.clone("Read calc.py"), strings.clone("List tests"))
	append(&m.step_meta, Step_Meta{kind = .Read, status = .Done}, Step_Meta{kind = .Command, status = .Done})
	append(&th.messages, m)
	append(&st.threads, th)
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
}

codex_plan_render_main :: proc(args: []string) -> int {
	out := len(args) > 0 ? args[0] : "/tmp/diri-codex-plan-shots"
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	cpr.w, cpr.h = 1180, 820
	if !diri_os_headless_init(slice.contains(args, "1x") ? 1 : 2, 1) {
		fmt.eprintln("render-codex-plan: Metal unavailable")
		return 1
	}
	cpr.quads = diri_os_headless_quad_buf(&cpr.cap)
	cpr.out = out
	g_welcome_headless, g_wave_headless = true, true
	g_ss.fake_clock = true

	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	cpr_seed(fmt.tprintf("%s/calc", home))
	g_app.layout_store.restored = true
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1)
	g_app.sidebar_side = .Left
	g_app.sidebar_side_sp = spring_init(0)
	select_agent(&g_app, 0)

	// 1: the plan as far as Codex has written it (whole lines, as the daemon publishes them).
	full := CPR_PLAN
	partial := full[:strings.index(full, "2. Add")]
	cpr_plan(partial, true)
	cpr_both("01-writing")

	// 2: finished; the turn is over.
	cpr_plan(CPR_PLAN, false)
	th := &g_app.client.state.threads[0]
	th.running = false
	msg := &th.messages[1]
	msg.worked_secs = 38
	append(&msg.steps, strings.clone("Proposed a plan"))
	append(&msg.step_meta, Step_Meta{kind = .Other, status = .Done})
	sync_app_from_daemon(&g_app)
	cpr_both("02-ready")

	// 3: approved. The card is gone, the chat is out of Plan mode and Codex works through it.
	agent_events_clear_plan(CPR_TID)
	th = &g_app.client.state.threads[0]
	th.perm_mode = .Unset
	th.running = true
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("Implement the plan.")})
	work := Store_Message{model_id = strings.clone(CODEX_DEFAULT_MODEL_ID), started_at = 1_800_000_160, text = strings.clone("")}
	append(&work.steps, strings.clone("Edited calc.py"), strings.clone("Wrote tests/test_calc.py"))
	append(&work.step_meta, Step_Meta{kind = .Edit, add = 1, del = 1, status = .Done}, Step_Meta{kind = .Edit, add = 14, status = .Done})
	append(&th.messages, work)
	todos := make([dynamic]Agent_Todo, 0, 3, context.temp_allocator)
	append(&todos, Agent_Todo{text = "Fix add() in calc.py", status = .Completed})
	append(&todos, Agent_Todo{text = "Add tests/test_calc.py", status = .Completed})
	append(&todos, Agent_Todo{text = "Run python -m pytest tests", status = .In_Progress})
	tev := [1]Agent_Event{{kind = .Todos, todos = todos}}
	agent_events_apply(CPR_TID, tev[:])
	sync_app_from_daemon(&g_app)
	cpr_both("03-approved")
	g_ae_ui.todo_expanded = true
	cpr_both("04-tasks")
	return 0
}
