package diri

// Default access (approvals.odin): every chat starts in the Settings default ("Full access" unless
// the person changes it) through every start path, picked modes stay picked, and a ⌘T pick (mode,
// model, agent) is the new chat's own from the first frame through a daemon upgrade.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"
import "core:time"

@(private = "file")
DA_FAKE_CLAUDE :: `#!/bin/bash
printf '%s ' "$@" >> "@D@/argv.txt"
echo >> "@D@/argv.txt"
read -r first
echo '{"type":"system","subtype":"init","session_id":"sess-da"}'
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]},"session_id":"sess-da"}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","session_id":"sess-da"}'
cat > /dev/null
`

@(private = "file")
DA_FAKE_CODEX :: `#!/bin/bash
printf '%s ' "$@" >> "@D@/codex-argv.txt"
echo >> "@D@/codex-argv.txt"
cat > /dev/null
`

@(private = "file")
da_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-da-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
da_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
da_fakes :: proc(dir: string) {
	for f in ([2]struct{name, body: string}{{"claude", DA_FAKE_CLAUDE}, {"codex", DA_FAKE_CODEX}}) {
		script := fmt.tprintf("%s/%s", dir, f.name)
		body, _ := strings.replace_all(f.body, "@D@", dir, context.temp_allocator)
		_ = os.write_entire_file(script, body)
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	g_ask_agent_bin_override[.Claude] = fmt.aprintf("%s/claude", dir)
	g_ask_agent_bin_override[.Codex] = fmt.aprintf("%s/codex", dir)
}

@(private = "file")
da_unfake :: proc() {
	delete(g_ask_agent_bin_override[.Claude]); g_ask_agent_bin_override[.Claude] = ""
	delete(g_ask_agent_bin_override[.Codex]); g_ask_agent_bin_override[.Codex] = ""
}

@(private = "file")
da_daemon :: proc(d: ^Daemon, dir: string, load := false) {
	d^ = {}
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/state.json", dir)
	store_state_init(&d.state)
	if load do store_state_load(d.state_path, &d.state)
	if len(d.state.groups) == 0 do append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(dir)})
}

@(private = "file")
da_daemon_free :: proc(d: ^Daemon) {
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	for &u in d.closed_undo do store_thread_destroy(&u.thread)
	delete(d.closed_undo)
	store_state_destroy(&d.state)
	delete(d.state_path)
}

// The daemon loop until every job finished.
@(private = "file")
da_pump :: proc(d: ^Daemon) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 20_000 {
		ji := 0
		for ji < len(d.jobs) {
			daemon_drain_job_pipes(d, &d.jobs[ji])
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

// argv line `n` (0-based) the fake agent recorded.
@(private = "file")
da_argv :: proc(path: string, n: int) -> string {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 10_000 {
		lines := strings.split_lines(strings.trim_right(da_read(path), "\n"), context.temp_allocator)
		if len(lines) > n && len(lines[n]) > 0 do return lines[n]
		time.sleep(5 * time.Millisecond)
	}
	return ""
}

@(test)
test_default_access_provider_flags :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	has :: proc(argv: [dynamic]cstring, a, b: string) -> bool {
		for i in 0 ..< len(argv) - 1 do if argv[i] != nil && argv[i + 1] != nil && string(argv[i]) == a && string(argv[i + 1]) == b do return true
		return false
	}
	has1 :: proc(argv: [dynamic]cstring, a: string) -> bool {
		for x in argv do if x != nil && string(x) == a do return true
		return false
	}
	testing.expect_value(t, PERM_MODE_DEFAULT, Perm_Mode.Full)

	// Claude: Unset is Full access, Auto is the classifier mode; Unset never means ask-first.
	cl := model_spec_by_id("claude-opus-5-5")
	cl_cases := [?]struct{m: Perm_Mode, v: string}{{.Unset, "bypassPermissions"}, {.Auto, "auto"}, {.Full, "bypassPermissions"}, {.Ask, "default"}, {.Plan, "plan"}}
	for c in cl_cases {
		argv := build_provider_argv(cl, "", "hi", context.temp_allocator, nil, nil, true, c.m)
		testing.expect(t, has(argv, "--permission-mode", c.v), c.v)
		testing.expect(t, has(argv, "--permission-prompt-tool", "stdio"), "Auto's escalations still reach the card")
	}
	testing.expect_value(t, perm_mode_claude_name(.Auto), "auto")
	testing.expect_value(t, perm_mode_claude_name(.Unset), "bypassPermissions")
	testing.expect_value(t, perm_mode_effective(.Claude, .Unset), Perm_Mode.Full)

	// Codex app-server: the default (Unset) and Full access are never + danger-full-access;
	// Auto is "Approve for me" (workspace sandbox + Codex's reviewer); Ask still asks on the card.
	pol := [?]struct{m: Perm_Mode, ap, sb, rv: string}{
		{.Unset, "never", "danger-full-access", "user"},
		{.Auto, "on-request", "workspace-write", "guardian_subagent"},
		{.Full, "never", "danger-full-access", "user"},
		{.Ask, "untrusted", "read-only", "user"},
		{.Auto_Edit, "on-request", "workspace-write", "user"},
	}
	for c in pol {
		ap, sb := codex_server_policy(c.m)
		testing.expect(t, ap == c.ap && sb == c.sb && codex_server_reviewer(c.m) == c.rv, fmt.tprintf("%v: %s %s %s", c.m, ap, sb, codex_server_reviewer(c.m)))
	}
	cx_argv := codex_server_argv({"-c", `mcp_servers.diri.command="/x"`}, .Unset)
	testing.expect_value(t, string(cx_argv[len(cx_argv) - 2]), `mcp_servers.diri.default_tools_approval_mode="approve"`)
	cx_auto := codex_server_argv({"-c", `mcp_servers.diri.command="/x"`}, .Auto)
	testing.expect_value(t, string(cx_auto[len(cx_auto) - 2]), `mcp_servers.diri.default_tools_approval_mode="prompt"`) // MCP calls go to the reviewer too
	cx_full := codex_server_argv({"-c", `mcp_servers.diri.command="/x"`}, .Full)
	testing.expect_value(t, string(cx_full[len(cx_full) - 2]), `mcp_servers.diri.default_tools_approval_mode="approve"`)
	// Remote `codex exec`: Auto uses -c keys (an older CLI ignores them); Unset/Full use danger-full-access.
	cx := model_spec_by_id("gpt-6.2-sol")
	remote_auto := build_provider_argv(cx, "", "hi", context.temp_allocator, nil, nil, false, .Auto)
	testing.expect(t, has(remote_auto, "-c", `sandbox_mode="workspace-write"`), "remote codex exec sandbox")
	testing.expect(t, has(remote_auto, "-c", `approval_policy="on-request"`), "remote codex exec policy")
	testing.expect(t, has(remote_auto, "-c", `approvals_reviewer="guardian_subagent"`), "remote codex exec reviewer")
	testing.expect(t, !has1(remote_auto, "--approve-for-me") && !has(remote_auto, "-c", `sandbox_mode="danger-full-access"`), "no flag, no full access")
	testing.expect(t, has(build_provider_argv(cx, "", "hi", context.temp_allocator, nil, nil, false, .Unset), "-c", `sandbox_mode="danger-full-access"`), "remote default Full access")
	testing.expect(t, has(build_provider_argv(cx, "", "hi", context.temp_allocator, nil, nil, false, .Full), "-c", `sandbox_mode="danger-full-access"`), "remote Full access")
	testing.expect_value(t, perm_mode_effective(.Codex, .Auto), Perm_Mode.Auto)
	testing.expect_value(t, perm_mode_effective(.Codex, .Unset), Perm_Mode.Full)
	testing.expect(t, perm_mode_supported(.Codex, .Auto) && !perm_mode_supported(.Gemini, .Auto), "Auto where there is a classifier or a reviewer")

	// Gemini (agy): default (Unset) and Full skip permissions; Auto still falls back safely to Ask first.
	gem := gemini_acp_argv(nil, .Unset)
	testing.expect(t, has1(gem, "--dangerously-skip-permissions"), "Unset defaults to Full access")
	testing.expect(t, !has1(gemini_acp_argv(nil, .Auto), "--dangerously-skip-permissions"), "Auto must not skip permissions")
	testing.expect(t, has1(gemini_acp_argv(nil, .Full), "--dangerously-skip-permissions"), "Full skips permissions")
	testing.expect_value(t, gemini_acp_mode(.Unset), "")
	testing.expect_value(t, gemini_acp_mode(.Auto), "default")
	testing.expect_value(t, gemini_acp_mode(.Ask), "default")
	ask := gemini_acp_argv(nil, .Ask)
	testing.expect(t, !has1(ask, "--dangerously-skip-permissions"), "Ask asks")
	ag: Model_Spec = {id = "gemini-x", provider = .Gemini}
	testing.expect(t, has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Unset), "--dangerously-skip-permissions"))
	testing.expect(t, has(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Auto), "--mode", "plan"))
	testing.expect(t, !has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Auto), "--dangerously-skip-permissions"))
	testing.expect(t, has1(build_provider_argv(ag, "", "hi", context.temp_allocator, nil, nil, false, .Full), "--dangerously-skip-permissions"))

	// Requests that still arrive: Auto never silently allows on agents without a classifier/reviewer.
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Claude, .Auto), "Bash", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Gemini, .Auto), "Bash", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Grok, .Auto), "Bash", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Acp, .Auto), "Bash", nil), Approval_Auto.Ask)
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Codex, .Ask), "Bash", nil), Approval_Auto.Ask)

	// Plain names; Auto says what it becomes where there is no classifier.
	testing.expect_value(t, perm_mode_label(.Full), "Full access")
	testing.expect_value(t, perm_mode_label(.Auto), "Auto")
	testing.expect_value(t, perm_mode_label(.Ask), "Ask first")
	testing.expect_value(t, perm_mode_menu_note(.Claude, .Auto), "Asks only before risky actions")
	testing.expect_value(t, perm_mode_menu_note(.Codex, .Auto), "Asks only before risky actions")
	testing.expect_value(t, perm_mode_menu_note(.Gemini, .Auto), "Runs as Ask first with this agent")
	testing.expect_value(t, perm_mode_menu_note(.Grok, .Auto), "Runs as Ask first with this agent")
	testing.expect_value(t, perm_mode_menu_note(.Acp, .Auto), "Runs as Ask first with this agent")
	// A Codex request that still reaches Diri in Auto goes to the card, like Claude's.
	testing.expect_value(t, approval_auto_decision(&s, "/p", perm_mode_effective(.Codex, .Auto), "Bash", nil), Approval_Auto.Ask)
	for m in Perm_Mode do if m != .Unset do testing.expect_value(t, perm_mode_parse(perm_mode_wire(m)), m)
}

// Chats on the old default (stored without a mode) follow the new one; picked modes stay.
@(test)
test_default_access_migration :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	old := `{"version":1,"prefs":{},"groups":[{"name":"p","path":"/w/p"}],"threads":[` +
		`{"id":"t-old","group_idx":0,"title":"a","model_id":"claude-opus-5-5","messages":[]},` +
		`{"id":"t-full","group_idx":0,"title":"b","model_id":"claude-opus-5-5","perm_mode":"full","messages":[]},` +
		`{"id":"t-edit","group_idx":0,"title":"c","model_id":"claude-opus-5-5","perm_mode":"auto_edit","messages":[]},` +
		`{"id":"t-ask","group_idx":0,"title":"d","model_id":"gpt-6.2-sol","perm_mode":"ask","messages":[]}]}`
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	testing.expect(t, store_state_parse_json(transmute([]u8)old, &d.state))
	mode :: proc(d: ^Daemon, id: string) -> Perm_Mode {
		return perm_mode_resolved(perm_mode_for_thread(&d.state, &d.state.threads[store_find_thread(&d.state, id)]))
	}
	testing.expect_value(t, d.state.perm_default, Perm_Mode.Unset)
	testing.expect_value(t, mode(&d, "t-old"), Perm_Mode.Full) // was Auto-edit / Auto by default
	testing.expect_value(t, mode(&d, "t-full"), Perm_Mode.Full)
	testing.expect_value(t, mode(&d, "t-edit"), Perm_Mode.Auto_Edit)
	testing.expect_value(t, mode(&d, "t-ask"), Perm_Mode.Ask)

	// Settings > New chats start in: only chats on the default move.
	daemon_handle_client_line(&d, -1, `{"op":"set_default_perm_mode","mode":"ask"}`)
	testing.expect_value(t, mode(&d, "t-old"), Perm_Mode.Ask)
	testing.expect_value(t, mode(&d, "t-full"), Perm_Mode.Full)
	testing.expect_value(t, mode(&d, "t-ask"), Perm_Mode.Ask)
	daemon_handle_client_line(&d, -1, `{"op":"set_default_perm_mode","mode":"full"}`)
	testing.expect_value(t, mode(&d, "t-old"), Perm_Mode.Full)
	testing.expect_value(t, mode(&d, "t-edit"), Perm_Mode.Auto_Edit)
	testing.expect_value(t, mode(&d, "t-ask"), Perm_Mode.Ask)

	// The default and every explicit pick survive state.json (GUI restart, daemon upgrade); a
	// default chat is written without a mode, so it keeps following the setting.
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, false)
	js := strings.to_string(sb)
	testing.expect(t, strings.contains(js, `"perm_default":"full"`), js)
	n: Store_State
	store_state_init(&n)
	defer store_state_destroy(&n)
	testing.expect(t, store_state_parse_json(transmute([]u8)js, &n))
	testing.expect_value(t, n.perm_default, Perm_Mode.Full)
	testing.expect_value(t, n.threads[store_find_thread(&n, "t-old")].perm_mode, Perm_Mode.Unset)
	testing.expect_value(t, n.threads[store_find_thread(&n, "t-full")].perm_mode, Perm_Mode.Full)
	testing.expect_value(t, n.threads[store_find_thread(&n, "t-edit")].perm_mode, Perm_Mode.Auto_Edit)
	// The app reads the same value for the Settings row and the ⌘T control.
	sb2 := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb2, &d.state, true, true)
	testing.expect(t, strings.contains(strings.to_string(sb2), `"perm_default":"full"`))

	// A fork keeps a picked mode and keeps following the default otherwise.
	f := store_thread_branch_clone(&d.state.threads[store_find_thread(&d.state, "t-full")], 0, "t-f", "fork")
	defer store_thread_destroy(&f)
	testing.expect_value(t, f.perm_mode, Perm_Mode.Full)
}

// Every start path (new chat, follow-up resume, spawned subagent, scheduled run) launches in the
// default, and switching the default moves the next turn.
@(test)
test_default_access_every_start_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := da_dir("paths")
	defer os.remove_all(dir)
	da_fakes(dir)
	defer da_unfake()
	argvf := fmt.tprintf("%s/argv.txt", dir)

	d: Daemon
	da_daemon(&d, dir)
	defer da_daemon_free(&d)
	append(&d.state.threads, Store_Thread{id = strings.clone("t-1"), title = strings.clone("One"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0})

	// 1. A turn on a chat that never picked a mode.
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-1","group_idx":0,"model_id":"claude-opus-5-5","prompt":"first","cwd":""}`)
	a0 := da_argv(argvf, 0)
	testing.expect(t, strings.contains(a0, "--permission-mode bypassPermissions "), a0)
	testing.expect(t, da_pump(&d), "turn ends")
	testing.expect_value(t, d.state.threads[store_find_thread(&d.state, "t-1")].claude_sid, "sess-da")

	// 2. The follow-up resumes the CLI session, still in the default.
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-1","group_idx":0,"model_id":"claude-opus-5-5","prompt":"again","cwd":""}`)
	a1 := da_argv(argvf, 1)
	testing.expect(t, strings.contains(a1, "--resume sess-da") && strings.contains(a1, "--permission-mode bypassPermissions "), a1)
	testing.expect(t, da_pump(&d), "resume ends")

	// 3. A subagent spawned by the chat (MCP open_session / spawn_agent).
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","parent_session_id":"t-1","prompt":"sub task","model_id":"claude-opus-5-5"}`)
	a2 := da_argv(argvf, 2)
	testing.expect(t, strings.contains(a2, "--permission-mode bypassPermissions "), a2)
	testing.expect(t, da_pump(&d), "child ends")

	// 4. A scheduled run.
	sched_engine_init(&d.schedules, fmt.tprintf("%s/sched", dir), "")
	defer sched_engine_destroy(&d.schedules)
	d.schedules.no_fsync = true
	up := fmt.tprintf(`{{"op":"sched_upsert","when":"every weekday at 9","prompt":"nightly","cwd":"%s","model_id":"claude-opus-5-5"}}`, dir)
	uv, _ := json.parse_string(up, allocator = context.temp_allocator)
	_ = sched_handle_op(&d, "sched_upsert", uv.(json.Object))
	testing.expect_value(t, len(d.schedules.list), 1)
	now := diri_now_unix()
	_ = sched_fire(&d, 0, now, now, .Manual, 0)
	a3 := da_argv(argvf, 3)
	testing.expect(t, strings.contains(a3, "--permission-mode bypassPermissions "), a3)
	testing.expect(t, da_pump(&d), "run ends")

	// 5. The default moves to Auto: the next turn of a default chat follows, a picked one does not.
	daemon_handle_client_line(&d, -1, `{"op":"set_default_perm_mode","mode":"auto"}`)
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-1","group_idx":0,"model_id":"claude-opus-5-5","prompt":"third","cwd":""}`)
	a4 := da_argv(argvf, 4)
	testing.expect(t, strings.contains(a4, "--permission-mode auto "), a4)
	testing.expect(t, da_pump(&d), "third ends")
	daemon_handle_client_line(&d, -1, `{"op":"set_perm_mode","thread_id":"t-1","mode":"ask"}`)
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-1","group_idx":0,"model_id":"claude-opus-5-5","prompt":"fourth","cwd":""}`)
	a5 := da_argv(argvf, 5)
	testing.expect(t, strings.contains(a5, "--permission-mode default "), a5)
	testing.expect(t, da_pump(&d), "fourth ends")
}

// ⌘T picks (mode, model, agent) are the new chat's own: in the first frame, in the send, on the
// daemon's thread and argv, after the first state echo, after a GUI restart and a daemon upgrade.
@(test)
test_default_access_cmd_t_picks_survive :: proc(t: ^testing.T) {
	// g_perm_ui is app-wide: the frame tests' composers read and reset its ⌘T pick.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir := da_dir("cmdt")
	defer os.remove_all(dir)
	da_fakes(dir)
	defer da_unfake()

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent = -1
	app.prev_active_agent = -1
	app.split_vis.resizing_div = -1
	defer daemon_client_destroy(&app.client)
	daemon_client_init(&app.client, "", "", "")
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	// The client owns the write end: daemon_client_destroy closes it. Closing it here too closed
	// the fd number a second time, after another test had reused it (an ACP agent's pipe).
	app.client.fd = i32(fds[1])
	_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
	echo := fmt.tprintf(`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[{{"name":"proj","path":"%s"}}],"threads":[]}}}}`, dir)
	_ = daemon_client_apply_line(&app.client, echo)
	sync_app_from_daemon(app)

	d: Daemon
	da_daemon(&d, dir)
	defer da_daemon_free(&d)

	sends := make([dynamic]string, 0, 4, context.temp_allocator)
	read_sends :: proc(fd: posix.FD, out: ^[dynamic]string) {
		buf: [16384]u8
		acc := strings.builder_make(context.temp_allocator)
		for {
			n := posix.read(fd, raw_data(buf[:]), len(buf))
			if n <= 0 do break
			strings.write_bytes(&acc, buf[:n])
		}
		for ln in strings.split_lines(strings.to_string(acc), context.temp_allocator) do if strings.contains(ln, `"op":"send"`) do append(out, ln)
	}

	cases := [?]struct{model: string, mode: Perm_Mode, wire, flag: string}{
		{"claude-opus-5-5", .Full, `"perm_mode":"full"`, "--permission-mode bypassPermissions "},
		{"claude-opus-5-5", .Ask, `"perm_mode":"ask"`, "--permission-mode default "},
		{"gpt-6.2-sol", .Ask, `"perm_mode":"ask"`, ""}, // another agent: Codex over app-server
	}
	defer g_perm_ui.draft = .Unset
	for c, ci in cases {
		start_new_chat_home(app, 0)
		model_select_id(app, c.model)
		g_perm_ui.draft = c.mode // the ⌘T control's pick
		effort := effort_for_spec(model_spec_by_id(c.model))
		_ = field_append_text(&app.composer_field, fmt.tprintf("task %d", ci), true)
		submit_prompt(app, field_str(&app.composer_field))

		// First frame: the provisional chat already shows the picks.
		live := app_active_store_thread(app)
		testing.expect(t, live != nil, "new chat selected")
		if live == nil do continue
		id := strings.clone(live.id, context.temp_allocator)
		testing.expect_value(t, perm_ui_current(app, live), c.mode)
		testing.expect_value(t, model_current(app).id, c.model)
		g_perm_ui.draft = .Unset // a later ⌘T change must not reach this chat

		// The send carries them as the chat's own.
		clear(&sends)
		read_sends(fds[0], &sends)
		testing.expect_value(t, len(sends), 1)
		if len(sends) != 1 do continue
		line := sends[0]
		testing.expect(t, strings.contains(line, c.wire), line)
		testing.expect(t, strings.contains(line, fmt.tprintf(`"model_id":"%s"`, c.model)), line)
		if effort != .Default do testing.expect(t, strings.contains(line, fmt.tprintf(`"effort":"%s"`, effort_wire(effort))), line)

		// The daemon creates the thread with them and launches with them.
		daemon_handle_client_line(&d, -1, line)
		ti := store_find_thread(&d.state, id)
		testing.expect(t, ti >= 0, "daemon adopted the id")
		if ti < 0 do continue
		testing.expect_value(t, d.state.threads[ti].perm_mode, c.mode)
		testing.expect_value(t, d.state.threads[ti].model_id, c.model)
		if len(c.flag) > 0 {
			av := da_argv(fmt.tprintf("%s/argv.txt", dir), ci)
			testing.expect(t, strings.contains(av, c.flag), av)
			testing.expect(t, strings.contains(av, fmt.tprintf("--model %s ", c.model)), av)
		} else {
			av := da_argv(fmt.tprintf("%s/codex-argv.txt", dir), 0)
			testing.expect(t, strings.contains(av, "app-server"), av)
			testing.expect_value(t, d.jobs[len(d.jobs) - 1].codex.mode, Perm_Mode.Ask)
		}

		// The first daemon echo does not put the defaults back.
		_ = daemon_client_apply_line(&app.client, daemon_build_state_event(&d))
		sync_app_from_daemon(app)
		live = app_active_store_thread(app)
		testing.expect(t, live != nil && live.id == id, "still on the new chat")
		if live == nil do continue
		testing.expect_value(t, perm_ui_current(app, live), c.mode)
		testing.expect_value(t, model_current(app).id, c.model)
		testing.expect_value(t, effort_for_spec(model_current(app)), effort)
		clear(&sends)
		read_sends(fds[0], &sends)
		testing.expect_value(t, len(sends), 0)
	}
	for &j in d.jobs do if j.provider == .Codex && j.pid > 0 do diri_proc_kill_group(j.pid) // the fake app-server never answers
	testing.expect(t, da_pump(&d), "turns end")

	// GUI restart: a fresh client reading the daemon's state; daemon upgrade: a new daemon loading
	// state.json. The picks are still there.
	daemon_save_state(&d)
	c2: Daemon_Client
	daemon_client_init(&c2, "", "", "")
	defer daemon_client_destroy(&c2)
	_ = daemon_client_apply_line(&c2, daemon_build_state_event(&d))
	n: Daemon
	da_daemon(&n, dir, true)
	defer da_daemon_free(&n)
	for &th in d.state.threads {
		ci := store_find_thread(&c2.state, th.id)
		ni := store_find_thread(&n.state, th.id)
		testing.expect(t, ci >= 0 && ni >= 0)
		if ci < 0 || ni < 0 do continue
		testing.expect(t, th.perm_mode != .Unset, th.id)
		testing.expect_value(t, c2.state.threads[ci].perm_mode, th.perm_mode)
		testing.expect_value(t, n.state.threads[ni].perm_mode, th.perm_mode)
		testing.expect_value(t, c2.state.threads[ci].model_id, th.model_id)
		testing.expect_value(t, n.state.threads[ni].model_id, th.model_id)
	}
}

// A follow-up runs in the worktree the chat started in, not the project's main checkout.
@(test)
test_followup_sends_the_chats_own_folder :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_perm_ui, as above
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dir := da_dir("followup")
	defer os.remove_all(dir)
	wt := fmt.tprintf("%s/wt", dir)
	_ = os.make_directory_all(wt)

	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.notes_hydrated = true
	app.active_agent, app.prev_active_agent = -1, -1
	app.split_vis.resizing_div = -1
	defer daemon_client_destroy(&app.client)
	daemon_client_init(&app.client, "", "", "")
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	app.client.fd = i32(fds[1])
	_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
	_ = daemon_client_apply_line(&app.client, fmt.tprintf(
		`{{"ev":"state","state":{{"version":1,"prefs":{{"onboarding_completed":true}},"groups":[{{"name":"proj","path":"%s"}}],"threads":[{{"id":"t-wt","group_idx":0,"title":"One","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"first","steps":[]}},{{"from_user":false,"text":"done","steps":[]}}]}}]}}}}`,
		dir, wt, diri_now_unix()))
	sync_app_from_daemon(app)
	app.active_agent = find_agent_idx_by_id(app, "t-wt")
	if !testing.expect(t, app.active_agent >= 0, "chat loaded") do return
	_ = field_append_text(&app.composer_field, "again", true)
	submit_prompt(app, field_str(&app.composer_field))
	buf: [16384]u8
	n := posix.read(fds[0], raw_data(buf[:]), len(buf))
	sent := n > 0 ? string(buf[:n]) : ""
	testing.expectf(t, strings.contains(sent, `"op":"send"`) && strings.contains(sent, fmt.tprintf(`"cwd":"%s"`, wt)), "sent: %s", sent)
}

// Spawned children (open_session, tag_agent, nested grandchildren) copy whatever permission mode
// their parent is on, instead of falling back to the global/project default (e.g. Ask first).
@(test)
test_child_inherits_parent_perm_mode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := da_dir("child-perm")
	defer os.remove_all(dir)
	da_fakes(dir)
	defer da_unfake()
	argvf := fmt.tprintf("%s/argv.txt", dir)

	d: Daemon
	da_daemon(&d, dir)
	defer da_daemon_free(&d)
	d.state.perm_default = .Ask
	d.state.groups[0].perm_mode = .Ask

	append(&d.state.threads, Store_Thread{id = strings.clone("t-full"), title = strings.clone("Full Parent"), model_id = strings.clone("gemini-4-neon-high"), group_idx = 0, perm_mode = .Full})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-unset"), title = strings.clone("Default Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0})

	// 1. open_session child of a Full-access parent under an Ask-first default copies Full access.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","parent_id":"t-full","prompt":"sub 1","model_id":"claude-opus-5-5"}`)
	child_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
	testing.expect_value(t, d.state.threads[0].parent_id, "t-full")
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Full)
	a0 := da_argv(argvf, 0)
	testing.expect(t, strings.contains(a0, "--permission-mode bypassPermissions "), a0)
	testing.expect(t, da_pump(&d), "child 1 ends")

	// 2. Grandchild spawned from that child also inherits Full access.
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"open_session","kind":"chat","parent_session_id":"%s","prompt":"grand","model_id":"claude-opus-5-5"}}`, child_id))
	testing.expect_value(t, d.state.threads[0].parent_id, child_id)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Full)
	a1 := da_argv(argvf, 1)
	testing.expect(t, strings.contains(a1, "--permission-mode bypassPermissions "), a1)
	testing.expect(t, da_pump(&d), "grandchild ends")

	// 3. tag_agent child (@mention / diri_tag_agent) also inherits its parent's mode.
	daemon_handle_client_line(&d, -1, `{"op":"tag_agent","parent_session_id":"t-full","model_id":"claude-haiku-4-5","prompt":"@Haiku check"}`)
	ti := -1
	for &th, i in d.state.threads do if th.parent_id == "t-full" && th.id != child_id { ti = i; break }
	testing.expect(t, ti >= 0, "tagged child created")
	if ti >= 0 do testing.expect_value(t, d.state.threads[ti].perm_mode, Perm_Mode.Full)
	a2 := da_argv(argvf, 2)
	testing.expect(t, strings.contains(a2, "--permission-mode bypassPermissions "), a2)
	testing.expect(t, da_pump(&d), "tagged child ends")

	// 4. Parent on default (Unset) spawns a child on Unset, following the same default.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","parent_id":"t-unset","prompt":"sub def","model_id":"claude-opus-5-5"}`)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Unset)
	a3 := da_argv(argvf, 3)
	testing.expect(t, strings.contains(a3, "--permission-mode default "), a3)
	testing.expect(t, da_pump(&d), "unset child ends")

	// 5. Under a Full-access default, children of Ask-first and Plan parents keep Ask / Plan (no escalation).
	d.state.perm_default = .Full
	d.state.groups[0].perm_mode = .Full
	append(&d.state.threads, Store_Thread{id = strings.clone("t-ask"), title = strings.clone("Ask Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0, perm_mode = .Ask})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-plan"), title = strings.clone("Plan Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = 0, perm_mode = .Plan})

	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","parent_id":"t-ask","prompt":"sub ask","model_id":"claude-opus-5-5"}`)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Ask)
	a4 := da_argv(argvf, 4)
	testing.expect(t, strings.contains(a4, "--permission-mode default "), a4)
	testing.expect(t, da_pump(&d), "ask child ends")

	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","parent_id":"t-plan","prompt":"sub plan","model_id":"claude-opus-5-5"}`)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Plan)
	a5 := da_argv(argvf, 5)
	testing.expect(t, strings.contains(a5, "--permission-mode plan "), a5)
	testing.expect(t, da_pump(&d), "plan child ends")

	// 6. Top-level open_session (no parent) honors an explicit perm_mode and otherwise stays Unset.
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","group_idx":0,"perm_mode":"ask","model_id":"claude-opus-5-5"}`)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Ask)
	daemon_handle_client_line(&d, -1, `{"op":"open_session","kind":"chat","group_idx":0,"model_id":"claude-opus-5-5"}`)
	testing.expect_value(t, d.state.threads[0].perm_mode, Perm_Mode.Unset)
}
