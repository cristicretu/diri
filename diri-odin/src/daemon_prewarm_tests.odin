package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

when ODIN_OS != .Windows {

@(private = "file")
pwt_setup_dir :: proc(tag: string) -> string {
	dir := fmt.tprintf(
		"%s/diri-prewarm-%s-%d-%d",
		strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"),
		tag,
		os.get_pid(),
		time.to_unix_nanoseconds(time.now()),
	)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
pwt_write_fake_agy :: proc(dir: string, emit_early_banner := false) -> (agy_bin, log_path: string) {
	log_path = fmt.tprintf("%s/agy.log.jsonl", dir)
	script := fmt.tprintf("%s/fake_agy_acp.py", dir)
	_ = os.write_entire_file(script, FAKE_AGY_ACP)
	agy_bin = fmt.tprintf("%s/agy", dir)
	banner := emit_early_banner ? "printf 'agy booting...\\n'\n" : ""
	body := fmt.tprintf("#!/bin/sh\n%sAGY_FAKE_LOG='%s' exec /usr/bin/python3 '%s' \"$@\"\n", banner, log_path, script)
	_ = os.write_entire_file(agy_bin, body)
	_ = os.chmod(agy_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
pwt_write_fake_codex :: proc(dir: string) -> (codex_bin, log_path, argv_path: string) {
	log_path = fmt.tprintf("%s/codex.log.jsonl", dir)
	argv_path = fmt.tprintf("%s/codex.argv.txt", dir)
	script := fmt.tprintf("%s/fake_codex_app_server.py", dir)
	_ = os.write_entire_file(script, FAKE_CODEX_APP_SERVER)
	codex_bin = fmt.tprintf("%s/codex", dir)
	body := fmt.tprintf("#!/bin/sh\nprintf '%%s\\n' \"$@\" >> '%s'\nprintf -- '---\\n' >> '%s'\nCODEX_FAKE_LOG='%s' exec /usr/bin/python3 '%s'\n", argv_path, argv_path, log_path, script)
	_ = os.write_entire_file(codex_bin, body)
	_ = os.chmod(codex_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	return
}

@(private = "file")
pwt_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
pwt_daemon_init :: proc(d: ^Daemon, dir: string) {
	d^ = {}
	d.listen_fd = -1
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	d.state_path = strings.clone(fmt.tprintf("%s/state.json", dir))
	store_state_init(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("repo"), path = strings.clone(dir)})
	// Keep one dummy client connected so prewarm_tick does not treat the daemon as clientless.
	append(&d.clients, Daemon_Client_Conn{fd = -1})
}

@(private = "file")
pwt_reap_all :: proc(d: ^Daemon, timeout_ms := 3000) -> bool {
	start := time.tick_now()
	for len(d.reap_pids) > 0 && time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		ri := 0
		for ri < len(d.reap_pids) {
			ec: i32 = 0
			if diri_proc_wait_nonblock(d.reap_pids[ri], &ec) != 0 {
				ordered_remove(&d.reap_pids, ri)
			} else {
				ri += 1
			}
		}
		if len(d.reap_pids) > 0 do time.sleep(5 * time.Millisecond)
	}
	return len(d.reap_pids) == 0
}

@(private = "file")
pwt_daemon_cleanup :: proc(d: ^Daemon) {
	prewarm_clear(d)
	for &j in d.jobs {
		if j.pid > 0 && !j.exited {
			diri_proc_kill_group(j.pid)
			append(&d.reap_pids, j.pid)
		}
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	_ = pwt_reap_all(d, 3000)
	delete(d.reap_pids); delete(d.reap_hard)
	delete(d.clients)
	delete(d.state_path)
	turn_resume_daemon_destroy(&d.turn_resume)
	store_state_destroy(&d.state)
}

@(private = "file")
pwt_wait_prewarm_buf :: proc(d: ^Daemon, needle: string, timeout_ms := 5000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		prewarm_tick(d)
		if !d.prewarm.active do return false
		if strings.contains(string(d.prewarm.out_buf[:]), needle) do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
pwt_pump_jobs :: proc(d: ^Daemon, timeout_ms := 15_000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(timeout_ms) {
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
			if d.jobs[ji].acp != nil do acp_job_tick(d, &d.jobs[ji])
			if d.jobs[ji].codex != nil do codex_server_job_tick(d, &d.jobs[ji])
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
			} else {
				ji += 1
			}
		}
		if len(d.jobs) == 0 do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

@(private = "file")
pwt_send_prewarm :: proc(d: ^Daemon, tid, model_id, cwd, effort, perm: string, group_idx := 0) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"prewarm","thread_id":`)
	json_write_str(&sb, tid)
	fmt.sbprintf(&sb, `,"group_idx":%d,"model_id":`, group_idx)
	json_write_str(&sb, model_id)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, cwd)
	strings.write_string(&sb, `,"effort":`)
	json_write_str(&sb, effort)
	strings.write_string(&sb, `,"perm_mode":`)
	json_write_str(&sb, perm)
	strings.write_byte(&sb, '}')
	v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	if err == .None {
		if obj, ok := v.(json.Object); ok do daemon_handle_prewarm(d, obj)
	}
}

// Gemini (`agy acp`) prewarm: cache hit on fresh draft + early non-JSON stdout draining +
// second prewarmed follow-up turn resuming the saved session via `session/load`.
@(test)
test_prewarm_gemini_cache_hit_and_early_stdout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := pwt_setup_dir("gem-hit")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	agy_bin, log_path := pwt_write_fake_agy(dir, emit_early_banner = true)
	saved_bin := g_ask_agent_bin_override[.Gemini]
	g_ask_agent_bin_override[.Gemini] = agy_bin
	defer g_ask_agent_bin_override[.Gemini] = saved_bin

	d: Daemon
	pwt_daemon_init(&d, dir)
	defer pwt_daemon_cleanup(&d)

	// 1. New Home draft prewarm
	tid := "t-1798377000-c11111"
	pwt_send_prewarm(&d, tid, "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, d.prewarm.active && d.prewarm.provider == .Gemini, "Gemini prewarm active")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`), "initialize response buffered during prewarm")
	testing.expect(t, strings.contains(string(d.prewarm.out_buf[:]), "agy booting..."), "early non-JSON line buffered safely")
	warm_pid := d.prewarm.pid
	testing.expect(t, warm_pid > 0)

	// Create the new thread with the proposed tid and launch turn (no attachments).
	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid),
		model_id  = strings.clone("gemini-4-neon-high"),
		cwd       = strings.clone(dir),
		group_idx = 0,
		perm_mode = .Full,
	})
	spec := model_spec_by_id("gemini-4-neon-high")
	daemon_launch_thread_turn(&d, 0, spec, "hello warm gemini", dir, nil, true, defer_sync = true)

	testing.expect(t, !d.prewarm.active, "prewarm consumed on cache hit")
	testing.expect_value(t, len(d.jobs), 1)
	if len(d.jobs) == 1 {
		testing.expect_value(t, d.jobs[0].pid, warm_pid)
		testing.expect(t, d.jobs[0].acp != nil, "ACP state attached")
		_, in_new := d.jobs[0].acp.phase.(Acp_New)
		testing.expect(t, in_new, "buffered initialize response advanced synchronously straight into session/new")
	}

	testing.expect(t, pwt_pump_jobs(&d), "adopted Gemini turn completes")
	testing.expect_value(t, d.state.threads[0].gemini_sid, "agy-new-1")
	wire := pwt_read(log_path)
	testing.expect_value(t, strings.count(wire, "ARGV "), 1)
	testing.expect_value(t, strings.count(wire, `"method":"initialize"`), 1)
	testing.expect(t, strings.contains(wire, `"method":"session/new"`))
	testing.expect(t, strings.contains(wire, `"method":"session/prompt"`))

	// 2. Existing idle Gemini thread prewarm -> adopts warm process & jumps straight to session/load!
	pwt_send_prewarm(&d, tid, "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, d.prewarm.active && d.prewarm.provider == .Gemini, "existing idle Gemini thread prewarms")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`), "second initialize response buffered")
	warm_pid2 := d.prewarm.pid
	testing.expect(t, warm_pid2 > 0 && warm_pid2 != warm_pid)

	daemon_launch_thread_turn(&d, 0, spec, "follow up warm", dir, nil, false, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "second prewarm consumed")
	if len(d.jobs) == 1 {
		testing.expect_value(t, d.jobs[0].pid, warm_pid2)
		_, in_load := d.jobs[0].acp.phase.(Acp_Load)
		testing.expect(t, in_load, "buffered initialize response advanced synchronously straight into session/load")
	}
	testing.expect(t, pwt_pump_jobs(&d), "second adopted Gemini turn completes")
	wire2 := pwt_read(log_path)
	testing.expect_value(t, strings.count(wire2, "ARGV "), 2)
	testing.expect(t, strings.contains(wire2, `"method":"session/load","params":{"sessionId":"agy-new-1"`))
	testing.expect(t, pwt_reap_all(&d), "zero leaked/zombie pids")
}

// Gemini (`agy acp`): adding attachments (`--add-dir`) or changing perm mode / cwd / extra_args /
// account must NEVER reuse a mismatched prewarmed process, and clears the stale standby cleanly.
@(test)
test_prewarm_gemini_attachments_and_mismatch_miss :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := pwt_setup_dir("gem-miss")
	defer os.remove_all(dir)
	att_dir := fmt.tprintf("%s/att-folder", dir)
	_ = os.make_directory_all(att_dir)
	att_file := fmt.tprintf("%s/pic.png", att_dir)
	_ = os.write_entire_file(att_file, "png")
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	agy_bin, log_path := pwt_write_fake_agy(dir)
	saved_bin := g_ask_agent_bin_override[.Gemini]
	g_ask_agent_bin_override[.Gemini] = agy_bin
	defer g_ask_agent_bin_override[.Gemini] = saved_bin

	d: Daemon
	pwt_daemon_init(&d, dir)
	defer pwt_daemon_cleanup(&d)

	// Case A: Attachment added before Enter -> miss, cold spawn gets --add-dir, stale standby killed & reaped.
	tid1 := "t-1798377001-c22222"
	pwt_send_prewarm(&d, tid1, "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	stale_pid := d.prewarm.pid

	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid1),
		model_id  = strings.clone("gemini-4-neon-high"),
		cwd       = strings.clone(dir),
		group_idx = 0,
		perm_mode = .Full,
	})
	spec := model_spec_by_id("gemini-4-neon-high")
	atts := []string{att_file}
	daemon_launch_thread_turn(&d, 0, spec, "inspect image", dir, atts, true, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "stale zero-attachment prewarm cleared on miss")
	if len(d.jobs) == 1 {
		testing.expect(t, d.jobs[0].pid != stale_pid, "must not reuse zero-attachment process when attachments exist")
	}
	testing.expect(t, pwt_pump_jobs(&d), "cold Gemini turn with attachment completes")
	testing.expect(t, pwt_reap_all(&d), "stale prewarm pid reaped cleanly")
	wire := pwt_read(log_path)
	testing.expect(t, strings.contains(wire, fmt.tprintf(`"--add-dir", "%s"`, att_dir)), "cold spawn passed --add-dir for attachment folder")

	// Case B: Permission mode mismatch (prewarm Auto_Edit, launch Full) -> miss, cold spawn gets --dangerously-skip-permissions.
	tid2 := "t-1798377002-c33333"
	pwt_send_prewarm(&d, tid2, "gemini-4-neon-high", dir, "high", "auto_edit")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	stale_pid2 := d.prewarm.pid

	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid2),
		model_id  = strings.clone("gemini-4-neon-high"),
		cwd       = strings.clone(dir),
		group_idx = 0,
		perm_mode = .Full,
	})
	daemon_launch_thread_turn(&d, 1, spec, "full mode turn", dir, nil, true, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "perm-mismatched prewarm cleared")
	if len(d.jobs) == 1 {
		testing.expect(t, d.jobs[0].pid != stale_pid2, "must not reuse Auto_Edit process for Full turn")
	}
	testing.expect(t, pwt_pump_jobs(&d))
	testing.expect(t, pwt_reap_all(&d), "perm-mismatched standby reaped cleanly")
}

// Codex (`codex app-server`) prewarm: cache hit on fresh draft (`thread/start`) AND cache hit on
// existing idle thread (`thread/resume`), jumping past `.Init` synchronously on adoption.
@(test)
test_prewarm_codex_cache_hit_fresh_and_resume :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := pwt_setup_dir("codex-hit")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	codex_bin, log_path, _ := pwt_write_fake_codex(dir)
	saved_bin := g_ask_agent_bin_override[.Codex]
	g_ask_agent_bin_override[.Codex] = codex_bin
	defer g_ask_agent_bin_override[.Codex] = saved_bin

	d: Daemon
	pwt_daemon_init(&d, dir)
	defer pwt_daemon_cleanup(&d)

	// 1. Fresh Home draft -> warm adopt jumps straight into thread/start
	tid := "t-1798377010-c44444"
	spec := model_spec_by_id("gpt-6.2-sol")
	spec.effort = effort_clamp(spec, .High)
	pwt_send_prewarm(&d, tid, spec.id, dir, "high", "auto_edit")
	testing.expect(t, d.prewarm.active && d.prewarm.provider == .Codex, "Codex prewarm active")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`), "Codex initialize response buffered during prewarm")
	warm_pid := d.prewarm.pid
	testing.expect(t, warm_pid > 0)

	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid),
		model_id  = strings.clone(spec.id),
		cwd       = strings.clone(dir),
		group_idx = 0,
		perm_mode = .Auto_Edit,
	})
	daemon_launch_thread_turn(&d, 0, spec, "hello warm codex", dir, nil, true, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "Codex prewarm consumed on fresh turn")
	testing.expect_value(t, len(d.jobs), 1)
	if len(d.jobs) == 1 {
		testing.expect_value(t, d.jobs[0].pid, warm_pid)
		testing.expect(t, d.jobs[0].codex != nil)
		testing.expect_value(t, d.jobs[0].codex.phase, Codex_Phase.Start)
	}
	testing.expect(t, pwt_pump_jobs(&d), "adopted fresh Codex turn completes")
	testing.expect_value(t, d.state.threads[0].codex_sid, "thr-1")
	testing.expect_value(t, d.state.threads[0].messages[1].text, "Got: hello warm codex")
	wire1 := pwt_read(log_path)
	testing.expect_value(t, strings.count(wire1, `"method":"initialize"`), 1)
	testing.expect(t, strings.contains(wire1, `"method":"thread/start"`))

	// 2. Existing idle Codex thread -> warm adopt jumps straight into thread/resume
	pwt_send_prewarm(&d, tid, spec.id, dir, "high", "auto_edit")
	testing.expect(t, d.prewarm.active && d.prewarm.provider == .Codex, "existing idle Codex thread prewarms")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`), "second Codex initialize response buffered")
	warm_pid2 := d.prewarm.pid
	testing.expect(t, warm_pid2 > 0 && warm_pid2 != warm_pid)

	daemon_launch_thread_turn(&d, 0, spec, "resume warm codex", dir, nil, false, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "Codex prewarm consumed on resume turn")
	if len(d.jobs) == 1 {
		testing.expect_value(t, d.jobs[0].pid, warm_pid2)
		testing.expect(t, d.jobs[0].codex != nil)
		testing.expect_value(t, d.jobs[0].codex.phase, Codex_Phase.Resume)
	}
	testing.expect(t, pwt_pump_jobs(&d), "adopted resumed Codex turn completes")
	testing.expect_value(t, d.state.threads[0].messages[3].text, "Got: resume warm codex")
	wire2 := pwt_read(log_path)
	testing.expect_value(t, strings.count(wire2, `"method":"initialize"`), 2)
	testing.expect(t, strings.contains(wire2, `"method":"thread/resume"`))
	testing.expect(t, pwt_reap_all(&d), "zero leaked/zombie pids")
}

// Codex (`codex app-server`): perm mode / cwd / extra_args mismatch must miss and reap standby.
@(test)
test_prewarm_codex_key_mismatch_miss :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := pwt_setup_dir("codex-miss")
	defer os.remove_all(dir)
	other_dir := fmt.tprintf("%s/other", dir)
	_ = os.make_directory_all(other_dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	codex_bin, _, argv_path := pwt_write_fake_codex(dir)
	saved_bin := g_ask_agent_bin_override[.Codex]
	g_ask_agent_bin_override[.Codex] = codex_bin
	defer g_ask_agent_bin_override[.Codex] = saved_bin

	d: Daemon
	pwt_daemon_init(&d, dir)
	defer pwt_daemon_cleanup(&d)

	// Perm mismatch: prewarm Auto_Edit (approval_mode="prompt"), launch Full (approval_mode="approve").
	tid := "t-1798377020-c55555"
	spec := model_spec_by_id("gpt-6.2-sol")
	spec.effort = effort_clamp(spec, .High)
	pwt_send_prewarm(&d, tid, spec.id, dir, "high", "auto_edit")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	stale_pid := d.prewarm.pid

	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid),
		model_id  = strings.clone(spec.id),
		cwd       = strings.clone(dir),
		group_idx = 0,
		perm_mode = .Full,
	})
	daemon_launch_thread_turn(&d, 0, spec, "full codex", dir, nil, true, defer_sync = true)
	testing.expect(t, !d.prewarm.active, "mismatched Codex prewarm cleared")
	if len(d.jobs) == 1 {
		testing.expect(t, d.jobs[0].pid != stale_pid, "must not adopt Auto_Edit Codex server for Full turn")
	}
	testing.expect(t, pwt_pump_jobs(&d))
	testing.expect(t, pwt_reap_all(&d), "stale Codex standby reaped")
	argv_log := pwt_read(argv_path)
	testing.expect(t, strings.contains(argv_log, `default_tools_approval_mode="prompt"`), "first standby had prompt")
	testing.expect(t, strings.contains(argv_log, `default_tools_approval_mode="approve"`), "cold Full launch got approve")

	// CWD mismatch: prewarm for `dir`, launch for `other_dir`.
	tid2 := "t-1798377021-c66666"
	pwt_send_prewarm(&d, tid2, spec.id, dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	stale_pid2 := d.prewarm.pid
	append(&d.state.threads, Store_Thread{
		id        = strings.clone(tid2),
		model_id  = strings.clone(spec.id),
		cwd       = strings.clone(other_dir),
		group_idx = 0,
		perm_mode = .Full,
	})
	daemon_launch_thread_turn(&d, 1, spec, "other cwd", other_dir, nil, true, defer_sync = true)
	testing.expect(t, !d.prewarm.active)
	if len(d.jobs) == 1 {
		testing.expect(t, d.jobs[0].pid != stale_pid2, "must not adopt process with different cwd")
	}
	testing.expect(t, pwt_pump_jobs(&d))
	testing.expect(t, pwt_reap_all(&d))
}

// Strict lifecycle hygiene: slot cap (1), TTL expiry, client disconnect, settings change,
// account switch, daemon shutdown, and daemon upgrade handoff reaping.
@(test)
test_prewarm_lifecycle_hygiene_and_invalidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := pwt_setup_dir("hygiene")
	defer os.remove_all(dir)
	acp_test_lock_dirs(dir)
	defer acp_test_unlock_dirs()

	agy_bin, _ := pwt_write_fake_agy(dir)
	codex_bin, _, _ := pwt_write_fake_codex(dir)
	saved_gem := g_ask_agent_bin_override[.Gemini]
	saved_cx := g_ask_agent_bin_override[.Codex]
	g_ask_agent_bin_override[.Gemini] = agy_bin
	g_ask_agent_bin_override[.Codex] = codex_bin
	defer {
		g_ask_agent_bin_override[.Gemini] = saved_gem
		g_ask_agent_bin_override[.Codex] = saved_cx
	}

	d: Daemon
	pwt_daemon_init(&d, dir)
	defer pwt_daemon_cleanup(&d)

	// 1. Slot cap (PREWARM_MAX_SLOTS == 1): switching Gemini -> Codex kills & reaps Gemini immediately.
	pwt_send_prewarm(&d, "t-1798377030-c70001", "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	gem_pid := d.prewarm.pid

	pwt_send_prewarm(&d, "t-1798377030-c70002", "gpt-6.2-sol", dir, "high", "full")
	testing.expect(t, d.prewarm.active && d.prewarm.provider == .Codex && d.prewarm.pid != gem_pid)
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	testing.expect(t, pwt_reap_all(&d), "replaced Gemini standby killed and reaped under slot cap")

	// 2. TTL expiry tears down idle Codex standby cleanly.
	d.prewarm.touched_at = diri_now_unix() - PREWARM_TTL_SEC
	prewarm_tick(&d)
	testing.expect(t, !d.prewarm.active, "TTL expiry clears standby")
	testing.expect(t, pwt_reap_all(&d), "TTL-expired standby reaped cleanly")

	// 3. Client disconnect tears down standby immediately.
	pwt_send_prewarm(&d, "t-1798377030-c70003", "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	clear(&d.clients)
	prewarm_tick(&d)
	testing.expect(t, !d.prewarm.active, "disconnect clears standby")
	testing.expect(t, pwt_reap_all(&d), "disconnected standby reaped cleanly")
	append(&d.clients, Daemon_Client_Conn{fd = -1})

	// 4. Settings change (`agent_defaults_set` and `save_prefs`) clears standby cleanly.
	pwt_send_prewarm(&d, "t-1798377030-c70004", "gpt-6.2-sol", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	daemon_handle_client_line(&d, -1, `{"op":"agent_defaults_set","agent":"codex","extra_args":"--oss"}`)
	testing.expect(t, !d.prewarm.active, "agent_defaults_set clears standby")
	testing.expect(t, pwt_reap_all(&d))
	// Reset extra_args back to empty so subsequent tests stay clean.
	agent_defaults_set_extra_args(.Codex, "")

	pwt_send_prewarm(&d, "t-1798377030-c70005", "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	daemon_handle_client_line(&d, -1, `{"op":"save_prefs","prefs":{"prompt_suggestions":false}}`)
	testing.expect(t, !d.prewarm.active, "save_prefs clears standby")
	testing.expect(t, pwt_reap_all(&d))

	// 5. Account switch (`accounts_use`) clears standby for that provider cleanly.
	saved_accounts := g_accounts
	g_accounts = {}
	defer {
		delete(g_accounts.dir)
		delete(g_accounts.home)
		for p in Agent_Provider do delete(g_accounts.active[p])
		for &a in g_accounts.accounts {
			delete(a.id)
			delete(a.name)
			delete(a.ident)
			delete(a.store)
			delete(a.diri1_id)
		}
		delete(g_accounts.accounts)
		g_accounts = saved_accounts
	}
	g_accounts.loaded = true
	g_accounts.dir = strings.clone(dir)
	g_accounts.home = strings.clone(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.codex", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/logins/codex/cx-a", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/logins/codex/cx-b", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/logins/codex/cx-a/auth.json", dir), `{"tokens":{"account_id":"acct-a"}}`)
	_ = os.write_entire_file(fmt.tprintf("%s/logins/codex/cx-b/auth.json", dir), `{"tokens":{"account_id":"acct-b"}}`)
	append(&g_accounts.accounts, Account{id = strings.clone("cx-a"), name = strings.clone("A"), provider = .Codex, ident = strings.clone("acct-a"), has_login = true})
	append(&g_accounts.accounts, Account{id = strings.clone("cx-b"), name = strings.clone("B"), provider = .Codex, ident = strings.clone("acct-b"), has_login = true})
	g_accounts.active[.Codex] = strings.clone("cx-a")

	pwt_send_prewarm(&d, "t-1798377030-c70006", "gpt-6.2-sol", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	testing.expect_value(t, d.prewarm.acct, "cx-a")
	daemon_handle_client_line(&d, -1, `{"op":"accounts_use","id":"cx-b"}`)
	testing.expect(t, !d.prewarm.active, "accounts_use clears standby")
	testing.expect(t, pwt_reap_all(&d), "account-switched standby reaped")

	// 6. Daemon shutdown op clears and reaps standby cleanly.
	pwt_send_prewarm(&d, "t-1798377030-c70007", "gpt-6.2-sol", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"userAgent"`))
	daemon_handle_client_line(&d, -1, `{"op":"shutdown"}`)
	testing.expect(t, d.quit_requested)
	testing.expect(t, !d.prewarm.active, "shutdown op clears standby")
	testing.expect(t, pwt_reap_all(&d), "shutdown standby reaped")

	// 7. Upgrade handoff discipline: prewarm_clear before handoff JSON puts standby PID into reap_pids.
	d.quit_requested = false
	pwt_send_prewarm(&d, "t-1798377030-c70008", "gemini-4-neon-high", dir, "high", "full")
	testing.expect(t, pwt_wait_prewarm_buf(&d, `"protocolVersion": 1`))
	handoff_pid := d.prewarm.pid
	prewarm_clear(&d)
	testing.expect(t, !d.prewarm.active)
	sb := strings.builder_make(context.temp_allocator)
	daemon_handoff_write_json(&d, &sb)
	hjson := strings.to_string(sb)
	testing.expect(t, strings.contains(hjson, fmt.tprintf(`"reap_pids":[%d`, handoff_pid)), "handoff JSON carries standby pid for new daemon to reap")
	testing.expect(t, pwt_reap_all(&d), "handoff standby reaped cleanly")
}

// 2x Retina headless Metal visual comparison for PR verification:
//   odin test src -define:PREWARM_SHOT_OUT=/tmp/diri-prewarm-shots -define:ODIN_TEST_NAMES=diri.test_prewarm_visual_png ...
PREWARM_SHOT_OUT :: #config(PREWARM_SHOT_OUT, "")

@(test)
test_prewarm_visual_png :: proc(t: ^testing.T) {
	when PREWARM_SHOT_OUT == "" do return
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory_all(PREWARM_SHOT_OUT)
	tmp_dir := pwt_setup_dir("shot")
	defer os.remove_all(tmp_dir)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = tmp_dir
	prompt_stash_reset_for_tests()
	g_marks_still = true
	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_ng := g_app.new_chat_group
	defer {
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		g_app.new_chat_group = saved_ng
		prompt_stash_reset_for_tests()
		g_test_data_dir = prev_data_dir
		field_clear(&g_app.composer_field)
	}
	g_app.size_tier = .Default
	g_app.active_agent = -1
	g_app.new_chat_group = 0
	g_composer_footer = {}

	Row :: struct {
		name:      string,
		cmd:       string,
		cold_ms:   f32,
		warm_ms:   f32,
		cold_lbl:  string,
		warm_lbl:  string,
	}
	rows := [3]Row{
		{name = "Claude", cmd = "claude stream-json", cold_ms = 361.1, warm_ms = 0.2, cold_lbl = "361.1 ms", warm_lbl = "0.2 ms"},
		{name = "Codex",  cmd = "codex app-server",   cold_ms = 67.5,  warm_ms = 0.2, cold_lbl = "67.5 ms  (598.5 ms first boot)", warm_lbl = "0.2 ms"},
		{name = "Gemini", cmd = "agy acp",            cold_ms = 56.9,  warm_ms = 0.0, cold_lbl = "56.9 ms", warm_lbl = "0.0 ms"},
	}

	render_card :: proc(t: ^testing.T, dark: bool, rows: []Row, path: string) {
		W :: f32(920)
		H :: f32(630)
		PAD :: f32(40)
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		bg := th.surfaces[1]
		bg[3] = 1
		draw_rect(&dl, Rect{0, 0, W, H}, bg, 0)

		// Title & concise factual subtitle (measured locally on Apple Silicon, n=5)
		y := f32(54)
		draw_text(&dl, "Speculative prewarm handshake latency", PAD, y, 18, th.text, .Semibold)
		y += 22
		draw_text(&dl, "Median spawn + initialize on Apple Silicon (n=5) vs Enter adoption of buffered initialize.", PAD, y, 12.5, th.text_muted, .Regular)

		// Legend (flat squares, muted vs restrained emerald)
		cold_col := dark ? Color{0.40, 0.42, 0.46, 0.85} : Color{0.72, 0.74, 0.78, 0.92}
		warm_col := dark ? Color{0.24, 0.78, 0.48, 1.0} : Color{0.11, 0.60, 0.34, 1.0}
		leg_y := y + 26
		draw_rect(&dl, Rect{PAD, leg_y - 9, 10, 10}, cold_col, 2)
		draw_text(&dl, "Cold start", PAD + 16, leg_y, 11.5, th.text_secondary, .Medium)
		draw_rect(&dl, Rect{PAD + 104, leg_y - 9, 10, 10}, warm_col, 2)
		draw_text(&dl, "Prewarmed (adopted on Enter)", PAD + 120, leg_y, 11.5, th.text_secondary, .Medium)

		// Horizontal bar chart
		bar_x := PAD + 168
		bar_max_w := f32(430)
		max_ms := f32(380.0)
		ry := leg_y + 30
		for row in rows {
			draw_text(&dl, row.name, PAD, ry + 11, 13.5, th.text, .Semibold)
			draw_text(&dl, row.cmd, PAD, ry + 28, 11.5, th.text_muted, .Mono)

			// Cold bar
			cw := max(f32(3), (row.cold_ms / max_ms) * bar_max_w)
			draw_rect(&dl, Rect{bar_x, ry, cw, 11}, cold_col, 3)
			draw_text(&dl, row.cold_lbl, bar_x + cw + 10, ry + 10, 11.5, th.text_secondary, .Mono)

			// Prewarmed bar (minimum 3 pt hairline so 0.0–0.2 ms stays legible)
			ww := max(f32(3), (row.warm_ms / max_ms) * bar_max_w)
			draw_rect(&dl, Rect{bar_x, ry + 17, ww, 11}, warm_col, 3)
			draw_text(&dl, row.warm_lbl, bar_x + ww + 10, ry + 27, 11.5, th.text, .Mono)

			ry += 54
		}

		// Hairline divider
		div_y := ry + 6
		draw_rect(&dl, Rect{PAD, div_y, W - PAD * 2, 1}, th.border, 0)

		// Real Diri Odin Home composers for Gemini & Codex while typing (prewarm active)
		sec_y := div_y + 30
		draw_text(&dl, "Active draft composers (standby initialize runs while typing)", PAD, sec_y, 13.5, th.text, .Semibold)

		live := new(Store_Thread, context.temp_allocator)
		ime: [4]f32
		comp_w := W - PAD * 2

		// Gemini composer
		gem_spec := model_spec_by_id("gemini-4-neon-high")
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Compare shader pass timings against main and summarize regressions", true)
		ch1 := composer_desired_height(&g_app.composer_field, comp_w, false)
		c1 := Rect{PAD, sec_y + 18, comp_w, ch1}
		_, _, mode1, _ := draw_ff_input_message(
			&dl, c1, &g_app.composer_field, "Ask anything", "Gemini 4 Neon", gem_spec.logo_id,
			false, true, false, 1.0, &th, .Default, -100, -100, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit,
		)
		composer_footer_draw(&dl, &g_app, mode1, c1, live, false, .Gemini, &th, -100, -100, false)

		// Codex composer
		cx_spec := model_spec_by_id("codex")
		field_clear(&g_app.composer_field)
		_ = field_append_text(&g_app.composer_field, "Audit daemon handoff reaping for standby prewarm processes", true)
		ch2 := composer_desired_height(&g_app.composer_field, comp_w, false)
		c2 := Rect{PAD, c1.y + c1.h + 44, comp_w, ch2}
		_, _, mode2, _ := draw_ff_input_message(
			&dl, c2, &g_app.composer_field, "Ask anything", "Codex", cx_spec.logo_id,
			false, true, false, 1.0, &th, .Default, -100, -100, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit,
		)
		composer_footer_draw(&dl, &g_app, mode2, c2, live, false, .Codex, &th, -100, -100, false)

		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}

	render_card(t, true, rows[:], fmt.tprintf("%s/prewarm-benchmark-dark.png", PREWARM_SHOT_OUT))
	render_card(t, false, rows[:], fmt.tprintf("%s/prewarm-benchmark-light.png", PREWARM_SHOT_OUT))
}

}
