package diri

// Standby speculative pre-warm for local Claude (`claude -p --input-format stream-json`),
// Gemini (`agy acp`), and Codex (`codex app-server`) turns.
//
// While the user types in a new-chat composer (or a follow-up in an idle local Gemini/Codex
// thread), the GUI asks the daemon to pre-spawn at most PREWARM_MAX_SLOTS (1) standby process
// matching the draft/thread's exact key (provider, thread ID, model/effort, permission mode,
// cwd, extra_args/binary/env, account, and provider-specific handshake flags) and immediately
// sends `initialize`. CLI boot and handshake finish while the user types or pastes; no model
// request or session creation happens until Enter.
//
// Lifecycle hygiene:
// - Hard 1-slot cap (`PREWARM_MAX_SLOTS`): replacing a key kills & reaps the previous standby.
// - Idle TTL (`PREWARM_TTL_SEC`) & client-disconnect teardown keep idle memory at zero.
// - Explicit invalidation on daemon shutdown, daemon upgrade handoff (PID moves into `reap_pids`),
//   account switches, agent default / permission / preference / MCP / plugin changes, and
//   mismatched launches.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:strings"
import "core:testing"

PREWARM_TTL_SEC   :: i64(15)
PREWARM_MAX_SLOTS :: 1
PREWARM_MAX_BUF   :: 256 * 1024

Daemon_Prewarm :: struct {
	active:       bool,
	provider:     Agent_Provider,
	tid:          string,
	parent_id:    string,
	model_id:     string,
	effort:       Effort_Level,
	perm:         Perm_Mode,
	cwd:          string,
	extra_key:    string,
	auto_compact: i64,
	suggest:      bool,
	acct:         string,
	pid:          i32,
	stdin_fd:     i32,
	stdout_fd:    i32,
	stderr_fd:    i32,
	out_buf:      [dynamic]u8,
	touched_at:   i64,
	refresh_lock: Claude_Refresh_Lock, // claude_refresh_lock.odin
}

prewarm_provider_supported :: proc(p: Agent_Provider) -> bool {
	return p == .Claude || p == .Gemini || p == .Codex
}

prewarm_account :: proc(p: Agent_Provider, space: string) -> string {
	a := accounts_for_space(&g_accounts, p, space, diri_now_unix()).use
	if a == nil do return ""
	return a.id
}

// The app's side of the same question.
prewarm_view_account :: proc(p: Agent_Provider, group_idx: int) -> string {
	a := chat_account_view(p, group_idx).use
	return a != nil ? a.id : ""
}

prewarm_clear :: proc(d: ^Daemon) {
	pw := &d.prewarm
	if pw.pid > 0 {
		ec: i32 = 0
		if diri_proc_wait_nonblock(pw.pid, &ec) == 0 {
			if !claude_refresh_defer_kill(d, pw.pid, pw.refresh_lock.config_dir) {
				diri_proc_kill_group(pw.pid)
				append(&d.reap_pids, pw.pid)
			}
		}
	}
	claude_refresh_lock_release(&pw.refresh_lock)
	if pw.stdin_fd >= 0 do daemon_job_drop_stdin(pw.stdin_fd)
	if pw.stdout_fd >= 0 do diri_fd_close(pw.stdout_fd)
	if pw.stderr_fd >= 0 do diri_fd_close(pw.stderr_fd)
	delete(pw.tid)
	delete(pw.parent_id)
	delete(pw.model_id)
	delete(pw.cwd)
	delete(pw.extra_key)
	delete(pw.acct)
	delete(pw.out_buf)
	pw^ = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
}

prewarm_matches :: proc(
	pw: ^Daemon_Prewarm,
	provider: Agent_Provider,
	tid, model_id: string,
	effort: Effort_Level,
	perm: Perm_Mode,
	cwd, extra_key: string,
	acct := "",
	parent_id := "",
	auto_compact := i64(0),
	suggest := false,
) -> bool {
	if !pw.active || pw.pid <= 0 || pw.stdin_fd < 0 do return false
	if pw.provider != provider do return false
	if pw.tid != tid || pw.parent_id != parent_id || pw.perm != perm || pw.cwd != cwd || pw.extra_key != extra_key || pw.acct != acct do return false
	switch provider {
	case .Claude:
		return pw.model_id == model_id && pw.effort == effort && pw.auto_compact == auto_compact
	case .Gemini:
		// `agy acp` applies model & effort later via `session/set_model`, so switching Gemini
		// models while typing keeps the warm process as long as cwd, perm, account, extra_args,
		// tid, parent_id, and initialize capabilities match 100%.
		return pw.suggest == suggest
	case .Codex:
		// `computer_use_codex_cli_flags` bakes `fast_worker` from (model_id, effort) into argv.
		return pw.model_id == model_id && pw.effort == effort
	case .Grok, .Acp:
		return false
	}
	return false
}

daemon_handle_prewarm :: proc(d: ^Daemon, obj: json.Object) {
	tid := json_obj_str(obj, "thread_id", "")
	if len(tid) == 0 do return
	existing_idx := store_find_thread(&d.state, tid)
	existing_th: ^Store_Thread = existing_idx >= 0 ? &d.state.threads[existing_idx] : nil
	if !thread_id_is_client_proposed(tid) && existing_th == nil do return

	model_id := json_obj_str(obj, "model_id", "")
	if len(model_id) == 0 {
		if existing_th != nil && len(existing_th.model_id) > 0 {
			model_id = existing_th.model_id
		} else {
			model_id = len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id()
		}
	}
	spec := model_spec_by_id(model_id)
	if !prewarm_provider_supported(spec.provider) do return
	if existing_th != nil {
		// Claude takes `--resume <sid>` on argv; Gemini (`agy acp`) and Codex (`codex app-server`)
		// send session/resume|load or thread/resume over JSON-RPC after `initialize`, so idle
		// local Gemini/Codex threads can prewarm cleanly before a follow-up turn.
		if spec.provider == .Claude || len(existing_th.host) > 0 || existing_th.running || daemon_find_job(d, tid) >= 0 {
			return
		}
	}
	plugins_daemon_sync(d)
	if e, ok_e := effort_parse(json_obj_str(obj, "effort", "")); ok_e do spec.effort = effort_clamp(spec, e)
	launch_spec := model_resolve_for_launch(spec)
	agent_defaults_reload()

	thread_extra_args := existing_th != nil ? existing_th.extra_args : ""
	parent_id := existing_th != nil ? existing_th.parent_id : ""
	title := existing_th != nil ? existing_th.title : ""
	extra_key := agent_defaults_effective_extra_key(launch_spec.provider, thread_extra_args)
	style: string
	sandbox: Claude_Sandbox
	if launch_spec.provider == .Claude {
		style, sandbox = agent_defaults_claude()
		extra_key = claude_launch_key(extra_key, style, sandbox)
	}
	auto_compact := agent_defaults_auto_compact(launch_spec.provider)

	group_idx := existing_th != nil ? existing_th.group_idx : json_obj_int(obj, "group_idx", 0)
	req_cwd := json_obj_str(obj, "cwd", "")
	cwd := ""
	if existing_th != nil {
		cwd = daemon_thread_cwd(d, existing_th, req_cwd)
	} else {
		cwd = req_cwd
		if len(cwd) == 0 && group_idx >= 0 && group_idx < len(d.state.groups) {
			cwd = d.state.groups[group_idx].path
		}
	}

	perm_in := perm_mode_parse(json_obj_str(obj, "perm_mode", ""))
	tmp_th := Store_Thread{group_idx = group_idx, perm_mode = perm_in}
	th_ref := existing_th != nil ? existing_th : &tmp_th
	perm := perm_mode_resolved(perm_mode_for_thread(&d.state, th_ref))
	suggest := launch_spec.provider == .Gemini ? prompt_suggestion_enabled(d, th_ref, .Gemini) : false
	space := existing_th != nil ? daemon_thread_space(d, existing_th) : space_id_of_group(&g_accounts, d, group_idx)
	acct := prewarm_account(launch_spec.provider, space)
	now := diri_now_unix()

	// Already warm for this exact draft/thread and still alive: refresh TTL.
	if prewarm_matches(&d.prewarm, launch_spec.provider, tid, launch_spec.id, launch_spec.effort, perm, cwd, extra_key, acct, parent_id, auto_compact, suggest) {
		ec: i32 = 0
		if diri_proc_wait_nonblock(d.prewarm.pid, &ec) == 0 {
			d.prewarm.touched_at = now
			return
		}
	}
	// Enforce strict PREWARM_MAX_SLOTS (1) cap before spawning a replacement.
	prewarm_clear(d)

	// Build identical MCP configs & argv as daemon_launch_thread_turn for this provider & tid.
	argv: [dynamic]cstring
	init_line: string
	switch launch_spec.provider {
	case .Claude:
		inj := mcp_inject_env_and_args(
			mcp_target_from_provider(.Claude),
			Mcp_Inject_Spec{sock_path = d.sock_path, session_id = tid},
			true,
			context.temp_allocator,
		)
		extra := make([dynamic]string, 0, len(inj.extra_args) + 6, context.temp_allocator)
		for ea in inj.extra_args do append(&extra, ea)
		plugin_skill_args(&extra, .Claude) // plugin_agents.odin
		if bin_path, found := computer_use_discover_binary("", context.temp_allocator); found && len(bin_path) > 0 {
			fast_exec := model_is_fast_executor(launch_spec.id, launch_spec.effort)
			if cua_json, ok_j := computer_use_mcp_config_json(bin_path, .Claude, "", "", context.temp_allocator); ok_j {
				cua_json = cua_mcp_config_for_thread(cua_json, tid, d.sock_path, "", fast_worker = fast_exec)
				if written, ok := mcp_write_config_file_atomic(
					mcp_default_inject_dir(context.temp_allocator),
					cua_mcp_config_name(tid),
					cua_json,
					context.temp_allocator,
				); ok {
					append(&extra, "--mcp-config")
					append(&extra, written)
				}
			}
		}
		agent_extra_args_append(&extra, .Claude, "", context.temp_allocator)

		cl := claude_launch_for(style, sandbox, false, cwd)
		cl.auto_compact = auto_compact
		argv = build_provider_argv(launch_spec, "", "", context.temp_allocator, nil, extra[:], true, perm, false, cl)
		ask_apply_bin_override(.Claude, argv)
		acct = accounts_apply_argv(&g_accounts, .Claude, &argv, space)
		if len(g_ask_agent_bin_override[.Claude]) == 0 {
			if !agent_defaults_apply_argv(.Claude, &argv, context.temp_allocator) {
				_ = cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
			}
		}
		claude_mcp_wait_argv(&argv, launch_spec.id, claude_config_dir(), cwd) // claude_startup.odin
		init_line = `{"type":"control_request","request_id":"diri-init","request":{"subtype":"initialize"}}`

	case .Gemini:
		inj := mcp_inject_env_and_args(
			mcp_target_from_provider(.Gemini),
			Mcp_Inject_Spec{sock_path = d.sock_path, session_id = tid, parent_session_id = parent_id},
			true,
			context.temp_allocator,
		)
		user_extra := make([dynamic]string, 0, 8, context.temp_allocator)
		agent_extra_args_append(&user_extra, .Gemini, thread_extra_args, context.temp_allocator)
		argv = gemini_acp_argv(nil, perm, user_extra[:])
		ask_apply_bin_override(.Gemini, argv)
		acct = accounts_apply_argv(&g_accounts, .Gemini, &argv, space)
		agy_turn_prepare(&argv, inj.env_vars[:]) // agy_mcp.odin
		if len(g_ask_agent_bin_override[.Gemini]) == 0 {
			if !agent_defaults_apply_argv(.Gemini, &argv, context.temp_allocator) {
				_ = cli_resolve_local_argv(&argv, "agy", context.temp_allocator)
			}
		}
		init_line = acp_initialize_line(suggest)

	case .Codex:
		inj := mcp_inject_env_and_args(
			mcp_target_from_provider(.Codex),
			Mcp_Inject_Spec{sock_path = d.sock_path, session_id = tid, parent_session_id = parent_id},
			true,
			context.temp_allocator,
		)
		extra := make([dynamic]string, 0, len(inj.extra_args) + 12, context.temp_allocator)
		for ea in inj.extra_args do append(&extra, ea)
		if bin_path, found := computer_use_discover_binary("", context.temp_allocator); found && len(bin_path) > 0 {
			fast_exec := model_is_fast_executor(launch_spec.id, launch_spec.effort)
			if cua_args, ok_c := computer_use_codex_cli_flags(bin_path, context.temp_allocator, tid, d.sock_path, title, "Codex", fast_exec); ok_c {
				for ca in cua_args do append(&extra, ca)
			}
		}
		agent_extra_args_append(&extra, .Codex, thread_extra_args, context.temp_allocator)
		argv = codex_server_argv(extra[:], perm)
		ask_apply_bin_override(.Codex, argv)
		acct = accounts_apply_argv(&g_accounts, .Codex, &argv, space)
		mcpx_argv_env(&argv, inj.env_vars[:]) // mcpx_inject.odin: the token for shared MCP servers
		if len(g_ask_agent_bin_override[.Codex]) == 0 {
			if !agent_defaults_apply_argv(.Codex, &argv, context.temp_allocator) {
				_ = cli_resolve_local_argv(&argv, "codex", context.temp_allocator)
			}
		}
		init_line = codex_server_initialize_line()

	case .Grok, .Acp:
		return
	}
	rlock: Claude_Refresh_Lock
	if launch_spec.provider == .Claude {
		// Prewarm is speculative: if another launch is actively refreshing this account's OAuth token,
		// skip pre-spawning rather than contending with a real turn.
		l, _, _, _, wait := claude_refresh_gate_try_start(d, argv[:])
		if wait do return
		rlock = l
	}
	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")

	pid: i32 = -1
	in_fd: i32 = -1
	out_fd: i32 = -1
	err_fd: i32 = -1
	if daemon_spawn_turn_child(raw_data(argv), ccwd, &pid, &in_fd, &out_fd, &err_fd, existing_th != nil && existing_th.cwd_fixed) != 0 {
		claude_refresh_lock_release(&rlock)
		return
	}

	// Kick off provider `initialize` handshake right now while user types.
	if !daemon_job_send_line(in_fd, init_line) {
		claude_refresh_lock_release(&rlock)
		diri_proc_kill_group(pid)
		append(&d.reap_pids, pid)
		daemon_job_drop_stdin(in_fd)
		diri_fd_close(out_fd)
		diri_fd_close(err_fd)
		return
	}

	d.prewarm = Daemon_Prewarm{
		active       = true,
		provider     = launch_spec.provider,
		tid          = strings.clone(tid),
		parent_id    = strings.clone(parent_id),
		model_id     = strings.clone(launch_spec.id),
		effort       = launch_spec.effort,
		perm         = perm,
		cwd          = strings.clone(cwd),
		extra_key    = strings.clone(extra_key),
		auto_compact = auto_compact,
		suggest      = suggest,
		acct         = strings.clone(acct),
		pid          = pid,
		stdin_fd     = in_fd,
		stdout_fd    = out_fd,
		stderr_fd    = err_fd,
		touched_at   = now,
		refresh_lock = rlock,
	}
}

prewarm_tick :: proc(d: ^Daemon) {
	pw := &d.prewarm
	if !pw.active do return
	if len(d.clients) == 0 || diri_now_unix() - pw.touched_at >= PREWARM_TTL_SEC {
		prewarm_clear(d)
		return
	}
	rx: [4096]u8
	if pw.stdout_fd >= 0 {
		for {
			n := diri_fd_read_nonblock(pw.stdout_fd, raw_data(rx[:]), i32(len(rx)))
			if n > 0 {
				if len(pw.out_buf) + int(n) > PREWARM_MAX_BUF {
					// Never adopt a process whose buffered stdout had to be truncated.
					prewarm_clear(d)
					return
				}
				append(&pw.out_buf, ..rx[:n])
				if pw.refresh_lock.active && strings.contains(string(pw.out_buf[:]), "control_response") {
					claude_refresh_lock_on_progress(&pw.refresh_lock)
				}
			} else if n < 0 {
				prewarm_clear(d)
				return
			} else {
				break
			}
		}
	}
	if pw.stderr_fd >= 0 {
		for {
			n := diri_fd_read_nonblock(pw.stderr_fd, raw_data(rx[:]), i32(len(rx)))
			if n < 0 {
				diri_fd_close(pw.stderr_fd)
				pw.stderr_fd = -1
				break
			}
			if n == 0 do break
		}
	}
	ec: i32 = 0
	if diri_proc_wait_nonblock(pw.pid, &ec) != 0 {
		pw.pid = -1 // already reaped
		prewarm_clear(d)
	}
}

// Hands over the warm process to daemon_launch_thread_turn when it matches this turn 100%.
prewarm_take :: proc(
	d: ^Daemon,
	provider: Agent_Provider,
	tid: string,
	spec: Model_Spec,
	perm: Perm_Mode,
	cwd, extra_key: string,
	acct := "",
	parent_id := "",
	auto_compact := i64(0),
	suggest := false,
) -> (pid, in_fd, out_fd, err_fd: i32, out_acct: string, out_buf: [dynamic]u8, rlock: Claude_Refresh_Lock, ok: bool) {
	pw := &d.prewarm
	if !prewarm_matches(pw, provider, tid, spec.id, spec.effort, perm, cwd, extra_key, acct, parent_id, auto_compact, suggest) {
		return -1, -1, -1, -1, "", nil, {}, false
	}
	ec: i32 = 0
	if diri_proc_wait_nonblock(pw.pid, &ec) != 0 {
		pw.pid = -1
		prewarm_clear(d)
		return -1, -1, -1, -1, "", nil, {}, false
	}
	pid = pw.pid
	in_fd = pw.stdin_fd
	out_fd = pw.stdout_fd
	err_fd = pw.stderr_fd
	out_acct = strings.clone(pw.acct, context.temp_allocator)
	out_buf = pw.out_buf
	rlock = pw.refresh_lock
	pw.refresh_lock = {} // transferred to Daemon_Job
	delete(pw.tid)
	delete(pw.parent_id)
	delete(pw.model_id)
	delete(pw.cwd)
	delete(pw.extra_key)
	delete(pw.acct)
	pw^ = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	return pid, in_fd, out_fd, err_fd, out_acct, out_buf, rlock, true
}

// ── GUI side: pre-warm while the user types or pastes ────────────────────────

home_prewarm_cancel :: proc(app: ^App_State) {
	if app.home_prewarm_tlen > 0 || app.home_prewarm_klen > 0 {
		app.home_prewarm_tlen = 0
		app.home_prewarm_klen = 0
		_ = daemon_client_prewarm_cancel(&app.client)
	}
}

// Drops local tracking after submitting on an existing thread so the next frame does not send a
// redundant prewarm_cancel behind the send op that adopts the standby process.
home_prewarm_drop_local :: proc(app: ^App_State) {
	app.home_prewarm_tlen = 0
	app.home_prewarm_klen = 0
}

home_prewarm_take_tid :: proc(app: ^App_State) -> string {
	if app.home_prewarm_tlen <= 0 do return ""
	tid := strings.clone(string(app.home_prewarm_tid[:app.home_prewarm_tlen]), context.temp_allocator)
	app.home_prewarm_tlen = 0
	app.home_prewarm_klen = 0
	return tid
}

home_prewarm_tick :: proc(app: ^App_State, on_home: bool, can_prewarm_active := false) {
	if !daemon_client_connected(&app.client) || app.composer_field.len == 0 {
		home_prewarm_cancel(app)
		return
	}
	spec := model_current(app)
	if !prewarm_provider_supported(spec.provider) {
		home_prewarm_cancel(app)
		return
	}
	if on_home {
		if g_remote.machine != 0 || cloud_chosen(app) || (g_code_mode_draft && spec.provider == .Claude) || (len(app.composer_attachments) > 0 && spec.provider != .Codex) {
			home_prewarm_cancel(app)
			return
		}
		gidx := app.new_chat_group
		cwd := ""
		if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
			cwd = sidebar_group_path(&app.groups[gidx])
		}
		if len(cwd) > 0 && (app.checkout.mode == .New_Worktree || app.checkout.mode == .Sandbox) && app.checkout.is_git_repo {
			home_prewarm_cancel(app)
			return
		}
		eff := effort_for_spec(spec)
		perm := g_perm_ui.draft
		acct := prewarm_view_account(spec.provider, gidx)
		cwd_h := hash.fnv64a(transmute([]u8)cwd)
		key: string
		if spec.provider == .Gemini {
			key = fmt.tprintf("home:gemini|%d|%d|%x|%s", int(perm), gidx, cwd_h, acct)
		} else {
			key = fmt.tprintf("home:%s|%d|%d|%d|%x|%s", spec.id, int(eff), int(perm), gidx, cwd_h, acct)
		}
		if app.home_prewarm_tlen > 0 && key == string(app.home_prewarm_key[:app.home_prewarm_klen]) {
			return
		}
		tid := send_instant_new_id(context.temp_allocator)
		tn := min(len(tid), len(app.home_prewarm_tid))
		copy(app.home_prewarm_tid[:tn], tid[:tn])
		app.home_prewarm_tlen = tn
		kn := min(len(key), len(app.home_prewarm_key))
		copy(app.home_prewarm_key[:kn], key[:kn])
		app.home_prewarm_klen = kn
		_ = daemon_client_prewarm(&app.client, tid, gidx, spec.id, cwd, eff, perm)
		return
	}

	if !can_prewarm_active || spec.provider == .Claude || (len(app.composer_attachments) > 0 && spec.provider != .Codex) {
		home_prewarm_cancel(app)
		return
	}
	live := app_active_store_thread(app)
	if live == nil || live.running || len(live.host) > 0 || len(live.pending_ask.id) > 0 || len(live.tool_approvals) > 0 {
		home_prewarm_cancel(app)
		return
	}
	gidx := live.group_idx
	base_cwd := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		base_cwd = sidebar_group_path(&app.groups[gidx])
	}
	cwd := chat_send_cwd(live, base_cwd)
	eff := chat_effort(live, spec)
	perm := live.perm_mode
	acct := prewarm_view_account(spec.provider, gidx)
	cwd_h := hash.fnv64a(transmute([]u8)cwd)
	key: string
	if spec.provider == .Gemini {
		key = fmt.tprintf("th:%s|gemini|%d|%d|%x|%s", live.id, int(perm), gidx, cwd_h, acct)
	} else {
		key = fmt.tprintf("th:%s|%s|%d|%d|%d|%x|%s", live.id, spec.id, int(eff), int(perm), gidx, cwd_h, acct)
	}
	if app.home_prewarm_tlen > 0 && key == string(app.home_prewarm_key[:app.home_prewarm_klen]) {
		return
	}
	tn := min(len(live.id), len(app.home_prewarm_tid))
	copy(app.home_prewarm_tid[:tn], live.id[:tn])
	app.home_prewarm_tlen = tn
	kn := min(len(key), len(app.home_prewarm_key))
	copy(app.home_prewarm_key[:kn], key[:kn])
	app.home_prewarm_klen = kn
	_ = daemon_client_prewarm(&app.client, live.id, gidx, spec.id, cwd, eff, perm)
}

@(test)
test_prewarm_matches_and_ttl :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	pw := Daemon_Prewarm{
		active       = true,
		provider     = .Claude,
		tid          = "t-123-c1",
		model_id     = "claude-opus-5-5",
		effort       = .High,
		perm         = .Full,
		cwd          = "/tmp/repo",
		extra_key    = "--verbose",
		acct         = "acc-1",
		auto_compact = 80,
		pid          = 99999,
		stdin_fd     = 10,
	}
	testing.expect(t, prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Gemini, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c2", "claude-opus-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-sonnet-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .Medium, .Full, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Ask, "/tmp/repo", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/other", "--verbose", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/repo", "", "acc-1", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-2", "", 80))
	testing.expect(t, !prewarm_matches(&pw, .Claude, "t-123-c1", "claude-opus-5-5", .High, .Full, "/tmp/repo", "--verbose", "acc-1", "", 50))

	// Gemini key: cwd, perm, extra_key, acct, suggest must match 100%; model/effort are set later via session/set_model.
	gpw := Daemon_Prewarm{
		active    = true,
		provider  = .Gemini,
		tid       = "t-gem-c1",
		model_id  = "gemini-4-neon-high",
		effort    = .High,
		perm      = .Auto_Edit,
		cwd       = "/tmp/repo",
		extra_key = "--debug",
		acct      = "g-1",
		suggest   = true,
		pid       = 99998,
		stdin_fd  = 11,
	}
	testing.expect(t, prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Auto_Edit, "/tmp/repo", "--debug", "g-1", "", 0, true))
	testing.expect(t, prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-carbon-medium", .Medium, .Auto_Edit, "/tmp/repo", "--debug", "g-1", "", 0, true))
	testing.expect(t, !prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Full, "/tmp/repo", "--debug", "g-1", "", 0, true))
	testing.expect(t, !prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Auto_Edit, "/tmp/other", "--debug", "g-1", "", 0, true))
	testing.expect(t, !prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Auto_Edit, "/tmp/repo", "", "g-1", "", 0, true))
	testing.expect(t, !prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Auto_Edit, "/tmp/repo", "--debug", "g-2", "", 0, true))
	testing.expect(t, !prewarm_matches(&gpw, .Gemini, "t-gem-c1", "gemini-4-neon-high", .High, .Auto_Edit, "/tmp/repo", "--debug", "g-1", "", 0, false))

	// Codex key: provider, tid, model_id, effort, perm, cwd, extra_key, acct must match 100%.
	cpw := Daemon_Prewarm{
		active    = true,
		provider  = .Codex,
		tid       = "t-cx-c1",
		model_id  = "gpt-6.2-sol",
		effort    = .High,
		perm      = .Auto_Edit,
		cwd       = "/tmp/repo",
		extra_key = "-c foo=1",
		acct      = "c-1",
		pid       = 99997,
		stdin_fd  = 12,
	}
	testing.expect(t, prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .High, .Auto_Edit, "/tmp/repo", "-c foo=1", "c-1"))
	testing.expect(t, !prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .Low, .Auto_Edit, "/tmp/repo", "-c foo=1", "c-1"))
	testing.expect(t, !prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .High, .Full, "/tmp/repo", "-c foo=1", "c-1"))
	testing.expect(t, !prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .High, .Auto_Edit, "/tmp/other", "-c foo=1", "c-1"))
	testing.expect(t, !prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .High, .Auto_Edit, "/tmp/repo", "", "c-1"))
	testing.expect(t, !prewarm_matches(&cpw, .Codex, "t-cx-c1", "gpt-6.2-sol", .High, .Auto_Edit, "/tmp/repo", "-c foo=1", "c-2"))
}
