package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
sg_utc_zone :: proc(t: i64, _: rawptr) -> i64 {return 0}

@(private = "file")
SG_UTC :: Sched_Zone{offset = sg_utc_zone}

@(private = "file")
sg_utc :: proc(y, mo, d, h, mi: i64) -> i64 {
	return sched_days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60
}

@(private = "file", thread_local)
g_sg_launches: int

@(private = "file")
sg_test_launch :: proc(d: ^Daemon, tidx: int, s: ^Schedule) {
	g_sg_launches += 1
	th := &d.state.threads[tidx]
	th.running = true
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(s.prompt)})
}

@(private = "file")
sg_scratch :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-sched-gate-%s-%d", strings.trim_right(base, "/"), name, time.now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
sg_daemon :: proc(dir: string, now: i64) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state_path = fmt.aprintf("%s/state.json", dir)
	d.schedules.now_override = now
	d.schedules.zone = SG_UTC
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", dir), "")
	d.schedules.launch_hook = sg_test_launch
	d.schedules.no_fsync = true
	return d
}

@(private = "file")
sg_daemon_free :: proc(d: ^Daemon) {
	sched_engine_destroy(&d.schedules)
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(d.clients)
	delete(d.reap_pids); delete(d.reap_hard)
	free(d)
}

@(private = "file")
sg_op :: proc(d: ^Daemon, line: string) -> json.Object {
	v, err := json.parse_string(line, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	reply := sched_handle_op(d, json_obj_str(o, "op", ""), o)
	rv, _ := json.parse_string(reply, allocator = context.temp_allocator)
	ro, _ := rv.(json.Object)
	return ro
}

@(private = "file")
sg_wait_gates :: proc(d: ^Daemon, max_ms := 3000) -> bool {
	t0 := time.tick_now()
	for len(d.schedules.gates) > 0 {
		sched_tick(d)
		if len(d.schedules.gates) == 0 do return true
		if i64(time.duration_milliseconds(time.tick_since(t0))) >= i64(max_ms) do return false
		time.sleep(10 * time.Millisecond)
	}
	return true
}

@(test)
test_sched_gate_serialization_and_backward_compat :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// 1. Timeout clamping rules: <= 0 defaults to 15; clamps to 1..120.
	testing.expect_value(t, sched_gate_timeout_clamp(0), SCHED_GATE_TIMEOUT_DEFAULT)
	testing.expect_value(t, sched_gate_timeout_clamp(-10), SCHED_GATE_TIMEOUT_DEFAULT)
	testing.expect_value(t, sched_gate_timeout_clamp(1), 1)
	testing.expect_value(t, sched_gate_timeout_clamp(45), 45)
	testing.expect_value(t, sched_gate_timeout_clamp(120), 120)
	testing.expect_value(t, sched_gate_timeout_clamp(999), 120)

	// 2. Old JSON without gate_script / gate_timeout_s / last_gate_* deserializes cleanly.
	old_line := `{"k":"s","id":"old-1","name":"Legacy check","prompt":"Check CI","model_id":"claude-opus-5-5","cwd":"/tmp/app","group_idx":0,"rule":{"kind":"weekly","days":62,"minute":540,"every":0,"phase":0,"at":0},"paused":false,"wake_mac":false,"created":1700000000,"last_due":1700000000}`
	v, perr := json.parse_string(old_line, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	s_old := sched_from_obj(v.(json.Object))
	defer schedule_destroy(&s_old)
	testing.expect_value(t, s_old.id, "old-1")
	testing.expect_value(t, s_old.gate_script, "")
	testing.expect_value(t, s_old.gate_timeout_s, SCHED_GATE_TIMEOUT_DEFAULT)
	testing.expect_value(t, s_old.last_gate_skipped_at, i64(0))
	testing.expect_value(t, s_old.last_gate_exit, 0)

	// 3. Round-trip through daemon journal, compaction, wire state, client apply, and MCP tools.
	dir := sg_scratch("serial")
	defer os.remove_all(dir)
	t0 := sg_utc(2026, 12, 8, 8, 0)
	saved_list, saved_loaded := g_sched_ui.list, g_sched_ui.loaded
	defer {
		g_sched_ui.list, g_sched_ui.loaded = saved_list, saved_loaded
	}
	sid: string
	{
		d := sg_daemon(dir, t0)
		defer sg_daemon_free(d)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-mcp"), cwd = strings.clone(dir), model_id = strings.clone(DEFAULT_MODEL_ID)})
		srv := Mcp_Server{caller_session_id = "t-mcp", direct_daemon = d}

		// Create via MCP with gate_script and an out-of-range timeout (250 -> clamped to 120).
		args, _ := json.parse_string(`{"prompt":"Triage PRs","when":"every weekday at 9","name":"Morning PR triage","gate_script":"git status --porcelain | grep -q .","gate_timeout_s":250}`, allocator = context.temp_allocator)
		res, is_err := mcp_dispatch_tool(&srv, "diri_schedule_agent", args.(json.Object), context.temp_allocator)
		testing.expectf(t, !is_err, "mcp upsert ok: %s", res)
		testing.expect(t, strings.contains(res, `"gate_script":"git status --porcelain | grep -q ."`), res)
		testing.expect(t, strings.contains(res, `"gate_timeout_s":120`), res)
		testing.expect_value(t, len(d.schedules.list), 1)
		sid = strings.clone(d.schedules.list[0].id, context.temp_allocator)
		testing.expect_value(t, d.schedules.list[0].gate_script, "git status --porcelain | grep -q .")
		testing.expect_value(t, d.schedules.list[0].gate_timeout_s, 120)

		// List via MCP includes gate_script and gate_timeout_s.
		empty, _ := json.parse_string(`{}`, allocator = context.temp_allocator)
		listed, lerr := mcp_dispatch_tool(&srv, "diri_list_schedules", empty.(json.Object), context.temp_allocator)
		testing.expect(t, !lerr && strings.contains(listed, `"gate_script":"git status --porcelain | grep -q ."`), listed)
		testing.expect(t, strings.contains(listed, `"gate_timeout_s":120`), listed)

		// Wire state -> client apply preserves gate fields.
		wire := sched_build_state_json(&d.schedules, "sched_state", 20)
		wv, werr := json.parse_string(wire, allocator = context.temp_allocator)
		testing.expect_value(t, werr, json.Error.None)
		testing.expect(t, sched_client_apply(wv.(json.Object)))
		testing.expect_value(t, len(g_sched_ui.list), 1)
		testing.expect_value(t, g_sched_ui.list[0].gate_script, "git status --porcelain | grep -q .")
		testing.expect_value(t, g_sched_ui.list[0].gate_timeout_s, 120)

		// Edit timeout only; gate_script is preserved.
		_ = sg_op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","gate_timeout_s":25}}`, sid))
		testing.expect_value(t, d.schedules.list[0].gate_script, "git status --porcelain | grep -q .")
		testing.expect_value(t, d.schedules.list[0].gate_timeout_s, 25)
		testing.expect(t, sched_compact(&d.schedules), "compacts cleanly")
	}
	{
		// Replay after restart preserves gate_script & gate_timeout_s.
		d := sg_daemon(dir, t0 + 60)
		defer sg_daemon_free(d)
		testing.expect_value(t, len(d.schedules.list), 1)
		testing.expect_value(t, d.schedules.list[0].gate_script, "git status --porcelain | grep -q .")
		testing.expect_value(t, d.schedules.list[0].gate_timeout_s, 25)

		// Explicitly clearing gate_script removes it.
		_ = sg_op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","gate_script":""}}`, sid))
		testing.expect_value(t, d.schedules.list[0].gate_script, "")
	}
}

@(test)
test_sched_gate_pass_skip_and_timeout :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // uses /bin/sh gate commands
	defer free_all(context.temp_allocator)

	dir := sg_scratch("exec")
	defer os.remove_all(dir)
	work_dir := fmt.tprintf("%s/repo", dir)
	_ = os.make_directory_all(work_dir)
	marker := fmt.tprintf("%s/ready.flag", work_dir)

	t0 := sg_utc(2026, 12, 8, 8, 0)
	d := sg_daemon(dir, t0)
	defer sg_daemon_free(d)
	g_sg_launches = 0

	// 1. Gate skip (exit 1): marker file does not exist yet -> 0 tokens spent, skipped cleanly, advances to next_due!
	rep := sg_op(d, fmt.tprintf(`{{"op":"sched_upsert","when":"every hour","prompt":"Process ready queue","cwd":"%s","gate_script":"echo noisy-stdout; echo noisy-stderr >&2; test -f ready.flag","gate_timeout_s":15}}`, work_dir))
	testing.expect(t, json_obj_bool(rep, "ok", false), "schedule created")
	sid := strings.clone(d.schedules.list[0].id, context.temp_allocator)

	d.schedules.now_override = sg_utc(2026, 12, 8, 9, 0)
	sched_tick(d)
	testing.expect(t, sg_wait_gates(d, 3000), "gate exited promptly")
	testing.expect_value(t, g_sg_launches, 0)
	testing.expect_value(t, len(d.state.threads), 0)
	{
		s := &d.schedules.list[0]
		testing.expect_value(t, len(s.runs), 1)
		testing.expect_value(t, s.runs[0].state, Sched_Run_State.Skipped)
		testing.expect(t, s.runs[0].gate_skipped, "marked gate_skipped")
		testing.expect_value(t, s.runs[0].gate_exit, 1)
		testing.expect(t, !s.runs[0].gate_timeout, "not a timeout")
		testing.expect_value(t, s.last_gate_skipped_at, sg_utc(2026, 12, 8, 9, 0))
		testing.expect_value(t, s.last_gate_exit, 1)
		testing.expect_value(t, s.next_due, sg_utc(2026, 12, 8, 10, 0))
	}

	// 2. Gate pass (exit 0): create ready.flag inside work_dir -> runs in work_dir, launches agent turn!
	_ = os.write_entire_file(marker, transmute([]u8)string("ok"))
	d.schedules.now_override = sg_utc(2026, 12, 8, 10, 0)
	sched_tick(d)
	testing.expect(t, sg_wait_gates(d, 3000), "passing gate exited promptly")
	testing.expect_value(t, g_sg_launches, 1)
	testing.expect_value(t, len(d.state.threads), 1)
	{
		s := &d.schedules.list[0]
		testing.expect_value(t, len(s.runs), 2)
		testing.expect_value(t, s.runs[1].state, Sched_Run_State.Running)
		testing.expect(t, !s.runs[1].gate_skipped, "passing run not marked skipped")
		testing.expect_value(t, s.next_due, sg_utc(2026, 12, 8, 11, 0))
		// Mark thread finished so the next hour can fire.
		ti := store_find_thread(&d.state, s.runs[1].tid)
		d.state.threads[ti].running = false
		append(&d.state.threads[ti].messages, Store_Message{text = strings.clone("Done.")})
		d.schedules.now_override = sg_utc(2026, 12, 8, 10, 2)
		sched_tick(d)
		testing.expect_value(t, s.runs[1].state, Sched_Run_State.Done)
	}

	// 3. Gate timeout: script sleeps past timeout -> killed cleanly, 0 tokens spent, recorded as timeout skip!
	_ = sg_op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","gate_script":"sleep 30","gate_timeout_s":1}}`, sid))
	d.schedules.gate_timeout_override_ms = 200
	d.schedules.now_override = sg_utc(2026, 12, 8, 11, 0)
	t_start := time.tick_now()
	sched_tick(d)
	testing.expect(t, sg_wait_gates(d, 2000), "timed-out gate killed and reaped")
	elapsed_ms := i64(time.duration_milliseconds(time.tick_since(t_start)))
	testing.expectf(t, elapsed_ms >= 180 && elapsed_ms < 1500, "timeout fired promptly (%d ms)", elapsed_ms)
	testing.expect_value(t, g_sg_launches, 1) // still 1 — no new agent turn!
	{
		s := &d.schedules.list[0]
		testing.expect_value(t, len(s.runs), 3)
		testing.expect_value(t, s.runs[2].state, Sched_Run_State.Skipped)
		testing.expect(t, s.runs[2].gate_skipped, "timeout marked gate_skipped")
		testing.expect(t, s.runs[2].gate_timeout, "timeout marked gate_timeout")
		testing.expect_value(t, s.runs[2].gate_exit, SCHED_GATE_EXIT_TIMEOUT)
		testing.expect_value(t, s.last_gate_skipped_at, sg_utc(2026, 12, 8, 11, 0))
		testing.expect_value(t, s.last_gate_exit, SCHED_GATE_EXIT_TIMEOUT)
		testing.expect_value(t, s.next_due, sg_utc(2026, 12, 8, 12, 0))
	}

	// 4. Missing cwd fails closed without running in daemon cwd.
	d.schedules.gate_timeout_override_ms = 0
	_ = sg_op(d, fmt.tprintf(`{{"op":"sched_upsert","id":"%s","cwd":"%s/does-not-exist","gate_script":"exit 0"}}`, sid, dir))
	d.schedules.now_override = sg_utc(2026, 12, 8, 12, 0)
	sched_tick(d)
	testing.expect_value(t, len(d.schedules.gates), 0)
	testing.expect_value(t, g_sg_launches, 1)
	{
		s := &d.schedules.list[0]
		testing.expect_value(t, len(s.runs), 4)
		testing.expect_value(t, s.runs[3].state, Sched_Run_State.Skipped)
		testing.expect(t, s.runs[3].gate_skipped)
		testing.expect_value(t, s.runs[3].gate_exit, SCHED_GATE_EXIT_SPAWN)
	}

	// 5. Journal replay retains gate skip facts.
	d2 := sg_daemon(dir, sg_utc(2026, 12, 8, 12, 5))
	defer sg_daemon_free(d2)
	testing.expect_value(t, len(d2.schedules.list), 1)
	s2 := &d2.schedules.list[0]
	testing.expect_value(t, len(s2.runs), 4)
	testing.expect(t, s2.runs[0].gate_skipped && s2.runs[0].gate_exit == 1)
	testing.expect(t, s2.runs[2].gate_skipped && s2.runs[2].gate_timeout && s2.runs[2].gate_exit == SCHED_GATE_EXIT_TIMEOUT)
	testing.expect_value(t, s2.last_gate_exit, SCHED_GATE_EXIT_SPAWN)
}

@(test)
test_sched_starter_templates_prefill_and_save :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	saved_list, saved_loaded, saved_page := g_sched_ui.list, g_sched_ui.loaded, g_sched_ui.page
	saved_ed_open := g_sched_ed.open
	defer {
		g_sched_ed.open = saved_ed_open
		g_sched_ed.pop = .None
		sched_page_close()
		g_sched_ui.list = saved_list
		g_sched_ui.loaded = saved_loaded
		g_sched_ui.page = saved_page
		g_sched_list = {}
	}

	g_sched_ui.list = nil
	g_sched_ui.loaded = true
	g_sched_ed.open = false
	g_sched_list = {}
	g_sched_list.test_accept = true
	sched_page_open(&g_app, .List, "")

	// 1. All 3 templates exist with valid rules and prompts.
	testing.expect_value(t, len(SCHED_TEMPLATES), 3)
	for tpl in SCHED_TEMPLATES {
		testing.expect(t, len(tpl.name) > 0 && len(tpl.prompt) > 0 && len(tpl.summary) > 0, "template fields populated")
		testing.expect(t, sched_rule_valid(tpl.rule), "template rule valid")
	}

	// 2. Keyboard navigation on empty list opens template 1 ("CI flake check") on Enter.
	testing.expect(t, sched_event(&g_app, Event{kind = .Key_Down, key = .Down}))
	testing.expect_value(t, g_sched_list.sel, 0)
	testing.expect(t, sched_event(&g_app, Event{kind = .Key_Down, key = .Down}))
	testing.expect_value(t, g_sched_list.sel, 1)
	testing.expect(t, sched_event(&g_app, Event{kind = .Key_Down, key = .Enter}))
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Edit)
	testing.expect_value(t, field_str(&g_sched_ed.name), SCHED_TEMPLATES[1].name)
	testing.expect_value(t, field_str(&g_sched_ed.prompt), SCHED_TEMPLATES[1].prompt)
	testing.expect_value(t, field_str(&g_sched_ed.gate_f), SCHED_TEMPLATES[1].gate_script)
	testing.expect_value(t, field_str(&g_sched_ed.gate_timeout_f), "15")
	testing.expect(t, !sched_ed_dirty(), "untouched template is not dirty so Escape exits cleanly")

	// Escape returns to empty list without discard prompt.
	testing.expect(t, sched_event(&g_app, Event{kind = .Key_Down, key = .Escape}))
	testing.expect_value(t, g_sched_ui.page, Sched_Page.List)
	testing.expect(t, !sched_ed_confirming(), "no discard prompt for untouched template")

	// 3. One-click save from template 0 ("Morning PR triage") emits full sched_upsert with gate_script & gate_timeout_s.
	g_sched_list.test_sent_len = 0
	g_sched_list.test_sent_count = 0
	sched_ed_begin_template(&g_app, 0)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Edit)
	testing.expect(t, sched_ed_save(&g_app), "one-click save succeeds")
	testing.expect_value(t, g_sched_list.test_sent_count, 1)
	sent := string(g_sched_list.test_sent[:g_sched_list.test_sent_len])
	testing.expect(t, strings.contains(sent, `"name":"Morning PR triage"`), sent)
	testing.expect(t, strings.contains(sent, `"gate_script":`), sent)
	testing.expect(t, strings.contains(sent, `"gate_timeout_s":15`), sent)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	testing.expect_value(t, len(g_sched_ui.list), 1)
	testing.expect_value(t, g_sched_ui.list[0].gate_script, SCHED_TEMPLATES[0].gate_script)

	// 4. Template 2 ("Weekly dependency audit") has no gate_script by default.
	g_sched_ui.list = nil
	g_sched_ed.open = false
	g_sched_list.test_sent_len = 0
	sched_ed_begin_template(&g_app, 2)
	testing.expect_value(t, field_str(&g_sched_ed.gate_f), "")
	testing.expect(t, sched_ed_save(&g_app))
	sent2 := string(g_sched_list.test_sent[:g_sched_list.test_sent_len])
	testing.expect(t, strings.contains(sent2, `"name":"Weekly dependency audit"`), sent2)
	testing.expect(t, !strings.contains(sent2, `"gate_script"`), sent2)
}

// 2x Retina headless Metal screenshots for visual PR verification:
//   odin test src -define:SCHED_GATE_PNG_OUT=/tmp/diri-sched-gate-shots -define:ODIN_TEST_NAMES=diri.test_sched_gate_png ...
SCHED_GATE_PNG_OUT :: #config(SCHED_GATE_PNG_OUT, "")

@(test)
test_sched_gate_png :: proc(t: ^testing.T) {
	when SCHED_GATE_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-sched-gate-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_active := g_app.active_agent
	saved_groups := g_app.group_count
	saved_g0 := g_app.groups[0]
	saved_locale := g_app.locale
	saved_list, saved_loaded, saved_page := g_sched_ui.list, g_sched_ui.loaded, g_sched_ui.page
	saved_ed_open := g_sched_ed.open
	defer {
		g_sched_ed.open = saved_ed_open
		g_sched_ed.pop = .None
		sched_page_close()
		g_sched_ui.list = saved_list
		g_sched_ui.loaded = saved_loaded
		g_sched_ui.page = saved_page
		g_sched_list = {}
		g_app.active_agent = saved_active
		g_app.group_count = saved_groups
		g_app.groups[0] = saved_g0
		g_app.locale = saved_locale
		g_marks_still = false
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(SCHED_GATE_PNG_OUT)
	g_marks_still = true
	g_app.locale = .EN
	g_app.active_agent = -1
	g_app.split_home_draft = 0
	g_app.group_count = 1
	ws_set(g_app.groups[0].name_buf[:], &g_app.groups[0].name_len, "dirijor")
	ws_set(g_app.groups[0].path_buf[:], &g_app.groups[0].path_len, "/Users/dev/dirijor")
	g_app.new_chat_group = 0

	render_sched :: proc(t: ^testing.T, w, h: f32, dark: bool, mx, my: f32, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		sheet := Rect{0, 0, w, h}
		draw_rect(&dl, sheet, th.surfaces[1], 0)
		ime: [4]f32
		g_app.mouse_x, g_app.mouse_y = mx, my
		_ = sched_page_draw(&dl, &g_app, sheet, 12, &th, mx, my, false, 1.0 / 60.0, &ime)
		bg := th.surfaces[1]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	now := diri_now_unix()
	z := SCHED_LOCAL_ZONE

	// 1. Schedule Editor with a pre-run check configured (Dark + Light)
	for dark in ([2]bool{true, false}) {
		g_sched_ui.list = nil
		g_sched_ui.loaded = true
		g_sched_ed.open = false
		g_sched_ui.from_group = 0
		sched_ed_begin_template(&g_app, 0)
		g_sched_ed.focus = .Gate_Script
		g_sched_ed.gate_f.cursor = g_sched_ed.gate_f.len
		g_sched_ed.gate_f.sel_anchor = -1
		path := fmt.tprintf("%s/sched-editor-%s.png", SCHED_GATE_PNG_OUT, dark ? "dark" : "light")
		render_sched(t, 780, 740, dark, -100, -100, path)
	}

	// 2. Scheduled Tasks list showing a schedule with a pre-run check & skipped status (Dark + Light)
	{
		run_skip1 := []Sched_C_Run{{rid = "r1", state = .Skipped, due = now - 1200, at = now - 1200, end = now - 1200, seen = true, gate_skipped = true, gate_exit = 1}}
		run_timeout := []Sched_C_Run{{rid = "r2", state = .Skipped, due = now - 3600, at = now - 3600, end = now - 3585, seen = true, gate_skipped = true, gate_exit = SCHED_GATE_EXIT_TIMEOUT, gate_timeout = true}}
		run_done := []Sched_C_Run{{rid = "r3", tid = "t-1", state = .Done, due = now - 86400, at = now - 86400, end = now - 86200, seen = true, result = "All PRs triaged"}}

		r_ci := Sched_Rule{kind = .Interval, every_min = 30}
		r_pr := Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 9 * 60}
		r_dep := Sched_Rule{kind = .Weekly, days = 1 << 1, minute = 10 * 60}
		r_bench := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 23 * 60}

		items := []Sched_C{
			{
				id = "s-ci", name = "CI flake check", prompt = "Inspect recent failed CI runs on main.",
				model_id = "claude-opus-5-5", group_idx = 0, rule = r_ci,
				gate_script = "gh run list --branch main --status failure --limit 1 --json databaseId --jq 'length > 0' | grep -q true",
				gate_timeout_s = 15, last_gate_skipped_at = now - 1200, last_gate_exit = 1,
				next_due = sched_next_after(r_ci, now, z), runs = run_skip1,
			},
			{
				id = "s-pr", name = "Morning PR triage", prompt = "Review open pull requests and flag blockers.",
				model_id = "claude-opus-5-5", group_idx = 0, rule = r_pr,
				gate_script = "gh pr list --state open --json number --jq 'length > 0' | grep -q true",
				gate_timeout_s = 15, next_due = sched_next_after(r_pr, now, z), runs = run_done,
			},
			{
				id = "s-dep", name = "Weekly dependency audit", prompt = "Audit project dependencies.",
				model_id = "claude-opus-5-5", group_idx = 0, rule = r_dep,
				next_due = sched_next_after(r_dep, now, z),
			},
			{
				id = "s-bench", name = "Nightly benchmark", prompt = "Run the benchmark suite.",
				model_id = "claude-opus-5-5", group_idx = 0, rule = r_bench, paused = true,
				gate_script = "git diff --quiet origin/main..HEAD && exit 1 || exit 0",
				gate_timeout_s = 30, last_gate_skipped_at = now - 3600, last_gate_exit = SCHED_GATE_EXIT_TIMEOUT,
				runs = run_timeout,
			},
		}

		for dark in ([2]bool{true, false}) {
			g_sched_ed.open = false
			g_sched_ui.list = items
			g_sched_ui.loaded = true
			g_sched_ui.version += 1
			g_sched_list = {}
			sched_page_open(&g_app, .List, "")
			path := fmt.tprintf("%s/sched-list-%s.png", SCHED_GATE_PNG_OUT, dark ? "dark" : "light")
			render_sched(t, 780, 470, dark, -100, -100, path)
		}
	}

	// 3. Empty Scheduled Tasks page with the 3 starter templates (Dark + Light)
	for dark in ([2]bool{true, false}) {
		g_sched_ed.open = false
		g_sched_ui.list = nil
		g_sched_ui.loaded = true
		g_sched_ui.version += 1
		g_sched_list = {}
		sched_page_open(&g_app, .List, "")
		path := fmt.tprintf("%s/sched-empty-templates-%s.png", SCHED_GATE_PNG_OUT, dark ? "dark" : "light")
		// First pass lays out hits so we can hover the first template row cleanly.
		render_sched(t, 780, 340, dark, -100, -100, path)
		for h in g_sched_ui.hits[:g_sched_ui.hit_n] {
			if h.act == .Template && h.arg == 0 {
				g_sched_ui.hover = {}
				g_sched_ui.hover.opacity = spring_init(1.0)
				render_sched(t, 780, 340, dark, h.r.x + 120, h.r.y + h.r.h * 0.5, path)
				break
			}
		}
	}
}
