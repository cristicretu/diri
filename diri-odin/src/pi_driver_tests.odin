package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

FAKE_PI_RPC :: #load("testdata/fake_pi_rpc.py", string)

@(private = "file")
pi_test_setup :: proc(name: string, mode := "normal") -> (dir, log, sess_dir: string) {
	dir = fmt.tprintf("%s/diri-pi-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	sess_dir = fmt.tprintf("%s/sessions", dir)
	_ = os.make_directory_all(sess_dir)
	log = fmt.tprintf("%s/log.jsonl", dir)
	script := fmt.tprintf("%s/fake_pi_rpc.py", dir)
	_ = os.write_entire_file(script, FAKE_PI_RPC)
	wrapper := fmt.tprintf("%s/pi", dir)
	_ = os.write_entire_file(wrapper, fmt.tprintf("#!/bin/sh\nPI_FAKE_LOG='%s' PI_FAKE_SESS_DIR='%s' PI_FAKE_MODE='%s' exec /usr/bin/python3 '%s' \"$@\"\n", log, sess_dir, mode, script))
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
pi_test_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(private = "file")
pi_test_turn :: proc(t: ^testing.T, d: ^Daemon, prompt: string, effort: Effort_Level = .Default) {
	th := &d.state.threads[0]
	spec := model_spec_by_id(th.model_id)
	spec.effort = effort
	fresh := acp_launch_prepare(th, spec, prompt, nil)
	effective := build_effective_prompt(th, .Acp, prompt, context.temp_allocator)
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone(th.model_id), text = strings.clone(prompt)})
	append(&th.messages, Store_Message{model_id = strings.clone(th.model_id), text = strings.clone("")})
	th.running = true
	argv, resumed := pi_build_argv(spec, th.acp_sid, th.acp_agent, nil, context.temp_allocator)
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	testing.expect_value(t, diri_proc_spawn_argv_stdin(raw_data(argv), "", &pid, &in_fd, &out_fd, &err_fd), 0)
	append(&d.jobs, Daemon_Job{
		thread_id  = strings.clone(th.id),
		msg_idx    = len(th.messages) - 1,
		provider   = .Acp,
		model_id   = strings.clone(th.model_id),
		pid        = pid,
		stdout_fd  = out_fd,
		stderr_fd  = err_fd,
		stdin_fd   = in_fd,
		started_at = diri_now_unix(),
	})
	live_begin(&d.jobs[len(d.jobs) - 1], "", spec)
	pi_job_begin(d, &d.jobs[len(d.jobs) - 1], spec, effective, fresh, "/tmp", nil, resumed)
}

@(private = "file")
pi_test_pump :: proc(d: ^Daemon, timeout_ms: int = 30_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if d.jobs[ji].pi != nil do pi_job_tick(d, &d.jobs[ji])
			if !d.jobs[ji].exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(d.jobs[ji].pid, &ec) != 0 {
					d.jobs[ji].exited = true
					d.jobs[ji].exit_code = ec
					daemon_drain_job_pipes(d, &d.jobs[ji])
				}
			}
			if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
				_ = daemon_finish_job(d, &d.jobs[ji])
				daemon_job_destroy(&d.jobs[ji])
				ordered_remove(&d.jobs, ji)
				continue
			}
			ji += 1
		}
		if len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(test)
test_pi_model_slug_and_compact_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, pi_is_model("acp:pi"), "bare pi model")
	testing.expect(t, pi_is_model("acp:pi/openrouter/anthropic/claude-opus-4-6"), "nested slash pi model")
	testing.expect(t, !pi_is_model("acp:opencode/foo"), "other acp agent is not pi")
	testing.expect_value(t, steer_way(.Acp, "acp:pi", false), Steer_Way.Pi_Rpc)
	testing.expect_value(t, steer_way(.Acp, "acp:pi/anthropic/claude-sonnet-4-5", false), Steer_Way.Pi_Rpc)
	testing.expect_value(t, steer_way(.Acp, "acp:pi", true), Steer_Way.None)

	reported := [?]Pi_Model_Ref{
		{provider = "anthropic", id = "claude-sonnet-4-5"},
		{provider = "openrouter", id = "anthropic/claude-opus-4-6"},
	}
	p1, m1, ok1 := pi_resolve_model_slug("openrouter/anthropic/claude-opus-4-6", reported[:])
	testing.expect(t, ok1, "reported nested slash slug resolved")
	testing.expect_value(t, p1, "openrouter")
	testing.expect_value(t, m1, "anthropic/claude-opus-4-6")

	p2, m2, ok2 := pi_resolve_model_slug("openai/gpt-5.3-codex", nil)
	testing.expect(t, ok2, "fallback first-slash split")
	testing.expect_value(t, p2, "openai")
	testing.expect_value(t, m2, "gpt-5.3-codex")

	c1, is1 := pi_parse_compact_cmd("/compact")
	testing.expect(t, is1 && c1 == "", "plain /compact")
	c2, is2 := pi_parse_compact_cmd("  /compact focus on auth changes  ")
	testing.expect(t, is2 && c2 == "focus on auth changes", "/compact with instructions")
	_, is3 := pi_parse_compact_cmd("/compactfoo")
	testing.expect(t, !is3, "/compactfoo is not /compact")
}

@(test)
test_pi_models_probe_parse_and_catalog :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	probe := strings.concatenate({
		`{"id":"1","type":"response","command":"get_state","success":true,"data":{"model":{"provider":"anthropic","id":"claude-sonnet-4-5","reasoning":true}}}`, "\n",
		`{"id":"2","type":"response","command":"get_available_models","success":true,"data":{"models":[`,
		`{"provider":"anthropic","id":"claude-sonnet-4-5","name":"Claude Sonnet 4.5","reasoning":true},`,
		`{"provider":"openrouter","id":"anthropic/claude-opus-4-6","name":"Claude Opus 4.6","reasoning":true},`,
		`{"provider":"openai","id":"gpt-4o-mini","name":"GPT-4o mini","reasoning":false}]}}`, "\n",
		`{"id":"3","type":"response","command":"get_available_thinking_levels","success":true,"data":{"levels":["off","low","medium","high","xhigh"]}}`, "\n",
	}, context.temp_allocator)

	out := make([dynamic]Acp_Model, 0, 8, context.temp_allocator)
	def_m, def_e := pi_models_parse_probe(probe, &out, context.temp_allocator)
	testing.expect_value(t, def_m, "anthropic/claude-sonnet-4-5")
	testing.expect(t, .High in def_e && .XHigh in def_e && .Off in def_e, "thinking levels parsed")
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0].id, "anthropic/claude-sonnet-4-5")
	testing.expect_value(t, out[1].id, "openrouter/anthropic/claude-opus-4-6")
	testing.expect(t, out[0].efforts != {}, "reasoning model gets effort set")
	testing.expect(t, out[2].efforts == {}, "non-reasoning model gets empty effort set")

	// Stat detection in acp_catalog finds `pi` with Pi logo (2) and RPC args.
	dir, _, _ := pi_test_setup("detect")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	entries := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	testing.expect_value(t, acp_catalog_probe(&entries), Model_Provider_Status.Ok)
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for e in entries do append(&ids, e.id)
	testing.expect(t, slice.contains(ids[:], "acp:pi"), "pi detected in catalog")
	testing.expect_value(t, acp_logo_for_model("acp:pi"), Logo_Kind.Pi)
	testing.expect_value(t, acp_label_for_model("acp:pi"), "Pi")
}

@(test)
test_pi_rpc_end_to_end_multi_turn_tools_and_resume :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // fake wrapper is /bin/sh
	defer free_all(context.temp_allocator)
	dir, log, _ := pi_test_setup("e2e", "ui_dialog")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-pi"),
		title    = strings.clone("Pi Chat"),
		model_id = strings.clone("acp:pi/openrouter/anthropic/claude-opus-4-6"),
		cwd      = strings.clone("/tmp"),
	})
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs); delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}

	// Turn 1: fresh session, selects nested-slash model + High thinking, runs edit tool + modal dialog cancel, lazily creates session file.
	pi_test_turn(t, &d, "Fix main.odin", .High)
	testing.expect(t, pi_test_pump(&d), "turn 1 finished cleanly")
	th := &d.state.threads[0]
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.acp_agent, "acp:pi")
	testing.expect(t, len(th.acp_sid) > 0 && os.exists(th.acp_sid), "lazy session file persisted after turn 1")
	testing.expect_value(t, th.ctx_used_tokens, i64(2320))
	testing.expect_value(t, th.ctx_window_tokens, i64(200000))
	testing.expect(t, strings.contains(th.messages[1].text, "Pi reply (openrouter/anthropic/claude-opus-4-6, high): Fix main.odin"), fmt.tprintf("unexpected reply: %q", th.messages[1].text))
	has_edit_step := false
	for s in th.messages[1].steps do if strings.contains(s, "Edited") && strings.contains(s, "main.odin") do has_edit_step = true
	testing.expect(t, has_edit_step, "edit tool step recorded")
	log_txt := pi_test_read(log)
	testing.expect(t, strings.contains(log_txt, `"ui_received"`) && strings.contains(log_txt, `"cancelled": true`), "extension_ui_request cancelled instead of deadlocking")

	// Turn 2: resumes the materialized session file with `--session <file>`.
	pi_test_turn(t, &d, "Now add a test", .Medium)
	testing.expect(t, pi_test_pump(&d), "turn 2 finished cleanly")
	testing.expect_value(t, th.last_error, "")
	testing.expect(t, strings.contains(th.messages[3].text, "Resumed reply (openrouter/anthropic/claude-opus-4-6, medium): Now add a test"), fmt.tprintf("unexpected resumed reply: %q", th.messages[3].text))

	// Turn 3: /compact invokes Pi native RPC compact command.
	pi_test_turn(t, &d, "/compact keep summary concise", .Default)
	testing.expect(t, pi_test_pump(&d), "turn 3 compact finished cleanly")
	testing.expect_value(t, th.last_error, "")
	testing.expect_value(t, th.ctx_used_tokens, i64(1200))
	compact_steps := strings.join(th.messages[5].steps[:], "|", context.temp_allocator)
	testing.expect_value(t, compact_steps, "Compacted the conversation · 48k → 1.2k tokens")
	testing.expect_value(t, th.messages[5].text, "Compacted the conversation · 48k → 1.2k tokens")
}

@(test)
test_pi_rpc_error_stop_reason_sets_thread_error :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	dir, _, _ := pi_test_setup("err", "error")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-pi-err"),
		title    = strings.clone("Pi Error"),
		model_id = strings.clone("acp:pi"),
		cwd      = strings.clone("/tmp"),
	})
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs); delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}

	pi_test_turn(t, &d, "Hello")
	testing.expect(t, pi_test_pump(&d), "error turn exited cleanly")
	testing.expect_value(t, d.state.threads[0].last_error, "API key invalid")
}

@(test)
test_pi_visual_screenshots :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	out_dir, has := os.lookup_env("DIRI_PI_VISUAL_DIR", context.allocator)
	if !has do return
	defer delete(out_dir)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless init") do return
	_ = os.make_directory_all(out_dir)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	// 1. Pi Terminal pane with Chinese Pinyin IME composition (ni'hao) underlined at cursor.
	vp := Rect{0, 0, 680, 260}
	m := term_compute_viewport_metrics(vp)
	ts := term_session_create(m.cols, m.rows, true)
	defer term_session_destroy(ts)
	ts.launch_agent = .Pi
	term_feed(ts, transmute([]u8)string(
		"\x1b[1mπ pi\x1b[0m \x1b[2m· claude-sonnet-4-5 · ~/work/diri\x1b[0m\r\n" +
		"\r\n" +
		"\x1b[32m✓\x1b[0m Ready. Type a prompt or /help.\r\n" +
		"\r\n" +
		"\x1b[36m❯\x1b[0m 请帮我检查 ",
	))
	marked_ev := Event{kind = .IME_Marked}
	marked_ev.text_len = i32(copy(marked_ev.text[:], "ni'hao"))
	_ = term_handle_text_event(ts, marked_ev)
	for dark in ([?]bool{true, false}) {
		th := dark ? theme_dark() : theme_light()
		dl := Draw_List{quads = quads, cap = qcap, clip = vp}
		bg := surface_color(&th, 1)
		draw_rect(&dl, vp, bg)
		ime_rect: [4]f32
		_ = draw_terminal_pane(&dl, ts, vp, true, &th, 0, &ime_rect)
		bg[3] = 1
		cp := strings.clone_to_cstring(fmt.tprintf("%s/pi-terminal-ime-%s.png", out_dir, dark ? "dark" : "light"), context.temp_allocator)
		_ = diri_os_headless_render_png(cp, dl.count, vp.w, vp.h, &bg[0])
	}

	// 2. Model Picker showing Pi + Pi's discovered sub-models & Intelligence slider.
	dir, _, _ := pi_test_setup("visual")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()
	pi_subs := [?]Acp_Model{
		{id = "anthropic/claude-sonnet-4-5", name = "Claude Sonnet 4.5", efforts = {.Off, .Minimal, .Low, .Medium, .High, .XHigh}},
		{id = "openrouter/anthropic/claude-opus-4-6", name = "Claude Opus 4.6", efforts = {.Off, .Minimal, .Low, .Medium, .High, .XHigh}},
		{id = "openai/gpt-5.3-codex", name = "GPT-5.3 Codex", efforts = {.Low, .Medium, .High, .XHigh}},
	}
	acp_models_keep("pi", pi_subs[:], preserve_efforts = false)
	// Publish a real catalog bank containing Claude, Codex and Pi so model_index_by_id("acp:pi")
	// resolves just as it does in the live app when sliding into Pi's sub-model list.
	prev_bank := models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
	append(&per[.Claude], Model_Entry{id = "claude-opus-4-6", label = "Claude Opus 4.6", short = "Opus 4.6", provider = .Claude, listed = true, efforts = {.Low, .Medium, .High, .Max}})
	append(&per[.Codex], Model_Entry{id = "gpt-5.3-codex", label = "GPT-5.3 Codex", short = "Codex", provider = .Codex, listed = true, efforts = {.Low, .Medium, .High, .XHigh}})
	append(&per[.Acp], Model_Entry{id = "acp:pi", label = "Pi", short = "Pi", provider = .Acp, listed = true})
	st := [Agent_Provider]Model_Provider_Status{.Claude = .Ok, .Codex = .Ok, .Gemini = .Unavailable, .Grok = .Unavailable, .Acp = .Ok}
	vis_bank := model_bank_build(&per, st, diri_now_unix(), context.temp_allocator)
	models_bank_publish(vis_bank)
	defer models_bank_publish(prev_bank)
	cat := model_catalog_slice()

	pvp := Rect{0, 0, 340, 320}
	for sub_view in ([?]bool{false, true}) {
		sel := sub_view ? "acp:pi/anthropic/claude-sonnet-4-5" : "acp:pi"
		model_picker_open_scoped(cat, sel, .High)
		g_picker.slide = spring_init(1)
		th := theme_dark()
		dl := Draw_List{quads = quads, cap = qcap, clip = pvp}
		bg := surface_color(&th, 0)
		draw_rect(&dl, pvp, bg)
		pw, ph := model_picker_size(cat)
		pr := Rect{20, 20, pw, ph}
		draw_surface(&dl, pr, 3, 14.0, &th, 2)
		_ = draw_model_picker(&dl, pr, cat, sel, 0, 0, &th, 13.0, 0)
		bg[3] = 1
		cp := strings.clone_to_cstring(fmt.tprintf("%s/pi-picker-%s.png", out_dir, sub_view ? "models" : "root"), context.temp_allocator)
		_ = diri_os_headless_render_png(cp, dl.count, pvp.w, pvp.h, &bg[0])
	}
}
