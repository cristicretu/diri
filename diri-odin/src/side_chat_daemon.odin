package diri

// Side chat, the daemon's half: a question about a Claude session that never enters it.
//
// Claude Code answers a `side_question` control request (its /btw) from the session's context, with
// no tools, while the main agent goes on working. The question and the answer are not written to the
// session's transcript, so the next turn doesn't know them. Earlier questions of the same side chat
// go along as `history`.
//
//   {"op":"side_ask","thread_id","ask_id","question","history":[{"question","response"}],
//    "model_id","effort","speed"}
//   {"ev":"side_answer","thread_id","ask_id","text"} or {…,"error"}
//
// A running Claude process of the session is asked over its stdin. Otherwise a process resumes the
// session just for this and ends after the answer; `--no-session-persistence` keeps it from adding
// its own bookkeeping lines to the transcript. It starts with the turn's own tools and model, which
// is what the session's prompt cache was made with. `side_question` takes no model of its own, so
// another model or level than the session's is asked that way too.
//
// Codex, Gemini and Grok have no such request. They are given the conversation as text, as when a
// session changes agents, in a run of their own that may read the project and change nothing.
//
// "model_id" and "speed" came later: without them it is the session's model.

import "core:encoding/json"
import "core:strings"

SIDE_ASK_MAX_MS :: i64(180_000)
SIDE_ASK_OLD    :: "Update Claude Code to use side chat."
@(private = "file")
SIDE_REQUEST :: "diri-side-"

Side_Ask :: struct {
	thread_id:  string,
	id:         string,
	request:    string, // the control request, as a line
	model_id:   string,
	effort:     Effort_Level,
	speed:      string, // Codex's
	own_model:  bool, // the app named the model
	text:       [dynamic]u8, // the answer so far, from an agent other than Claude
	fresh:      bool, // the next words start it again: what came before was said on the way
	why:        string, // what went wrong last
	live:       bool, // asked in the session's own process; else in one of its own
	pid:        i32,
	stdin_fd:   i32,
	stdout_fd:  i32,
	stderr_fd:  i32,
	out_buf:      [dynamic]u8,
	err_buf:      [dynamic]u8,
	started_ms:   i64,
	gated:        bool, // waiting in d.refresh_gate for OAuth refresh serialization
	refresh_lock: Claude_Refresh_Lock, // claude_refresh_lock.odin
}

side_failed :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude, .Acp: return "Claude couldn't answer."
	case .Codex:  return "Codex couldn't answer."
	case .Gemini: return "Gemini couldn't answer."
	case .Grok:   return "Grok couldn't answer."
	}
	return "Claude couldn't answer."
}

@(private = "file")
side_provider :: proc(a: ^Side_Ask) -> Agent_Provider {
	return model_spec_by_id(a.model_id).provider
}

side_request_line :: proc(ask_id, question: string, history: json.Array, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"type":"control_request","request_id":`)
	json_write_str(&sb, strings.concatenate({SIDE_REQUEST, ask_id}, context.temp_allocator))
	strings.write_string(&sb, `,"request":{"subtype":"side_question","question":`)
	json_write_str(&sb, question)
	strings.write_string(&sb, `,"history":[`)
	n := 0
	for v in history {
		o := v.(json.Object) or_continue
		q, r := json_obj_str(o, "question", ""), json_obj_str(o, "response", "")
		if len(q) == 0 || len(r) == 0 do continue
		if n > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"question":`)
		json_write_str(&sb, q)
		strings.write_string(&sb, `,"response":`)
		json_write_str(&sb, r)
		strings.write_byte(&sb, '}')
		n += 1
	}
	strings.write_string(&sb, `]}}`)
	return strings.to_string(sb)
}

// Can this session be asked? Claude, on this computer, with a conversation to ask about.
side_chat_available :: proc(th: ^Store_Thread) -> bool {
	if th == nil || len(th.host) > 0 do return false
	if th.running && model_spec_by_id(th.model_id).provider == .Claude do return true
	if p, ok := th.last_provider.?; ok && p != .Claude do return false // others answered since
	sid, _ := thread_resume_sid(th, .Claude)
	return len(sid) > 0
}

side_daemon_ask :: proc(d: ^Daemon, obj: json.Object) {
	a := Side_Ask{
		thread_id  = strings.clone(json_obj_str(obj, "thread_id", "")),
		id         = strings.clone(json_obj_str(obj, "ask_id", "")),
		pid        = -1,
		stdin_fd   = -1,
		stdout_fd  = -1,
		stderr_fd  = -1,
		started_ms = live_now_ms(),
	}
	if e, ok := effort_parse(json_obj_str(obj, "effort", "")); ok do a.effort = e
	question := strings.trim_space(text_lf(json_obj_str(obj, "question", "")))
	history, _ := obj["history"].(json.Array)
	ti := store_find_thread(&d.state, a.thread_id)
	model := json_obj_str(obj, "model_id", "")
	a.own_model = len(model) > 0
	if !a.own_model && ti >= 0 do model = d.state.threads[ti].model_id
	a.model_id = strings.clone(model)
	a.speed = strings.clone(json_obj_str(obj, "speed", ""))
	a.request = side_request_line(a.id, question, history, context.allocator)
	append(&d.side_asks, a)
	i := len(d.side_asks) - 1
	if len(a.id) == 0 || len(question) == 0 {
		side_finish(d, i, "", side_failed(side_provider(&d.side_asks[i])))
		return
	}
	if p := side_provider(&d.side_asks[i]); p != .Claude {
		if ti < 0 || !side_can_ask(p) || !side_ask_other(d, &d.side_asks[i], &d.state.threads[ti], question, history) do side_finish(d, i, "", side_failed(p))
		return
	}
	if side_ask_live(d, &d.side_asks[i]) || side_ask_own(d, &d.side_asks[i]) do return
	side_finish(d, i, "", side_failed(.Claude))
}

@(private = "file")
side_ask_live :: proc(d: ^Daemon, a: ^Side_Ask) -> bool {
	ji := daemon_find_job(d, a.thread_id)
	if ji < 0 do return false
	job := &d.jobs[ji]
	if job.provider != .Claude || job.exited || job.live.way != .Claude_Stdin || job.stdin_fd <= 0 do return false
	if a.own_model { // it can only answer as itself
		ti := store_find_thread(&d.state, a.thread_id)
		if ti < 0 || job.model_id != model_resolve_for_launch(model_spec_by_id(a.model_id)).id || a.effort != chat_effort(&d.state.threads[ti], model_spec_by_id(a.model_id)) do return false
	}
	a.live = ask_job_write(job, a.request)
	return a.live
}

// A process of its own, resuming the session.
@(private = "file")
side_ask_own :: proc(d: ^Daemon, a: ^Side_Ask) -> bool {
	a.live = false
	tidx := store_find_thread(&d.state, a.thread_id)
	if tidx < 0 do return false
	th := &d.state.threads[tidx]
	sid, _ := thread_resume_sid(th, .Claude)
	if len(sid) == 0 || len(th.host) > 0 do return false
	undo_at, undo_drop, undo_known := claude_undo_point(th)
	if !undo_known || (len(undo_at) > 0 && !claude_can_rewind()) do return false
	spec := model_spec_by_id(a.model_id)
	if spec.provider != .Claude do return false
	spec.effort = effort_clamp(spec, a.effort)
	spec = model_resolve_for_launch(spec)
	agent_defaults_reload()
	_, extra := daemon_turn_tool_args(d, th, spec)
	agent_extra_args_append(&extra, .Claude, th.extra_args, context.temp_allocator)
	append(&extra, "--no-session-persistence")
	perm := perm_mode_resolved(perm_mode_for_thread(&d.state, th))
	cwd := daemon_thread_cwd(d, th, "")
	cl := claude_launch_for(th.claude_style, th.claude_sandbox, true, cwd) // the session's own style: the same prompt, so its cache
	cl.resume_at, cl.drop_turn = undo_at, undo_drop
	argv := build_provider_argv(spec, sid, "", context.temp_allocator, nil, extra[:], true, perm, th.code_mode, cl)
	ask_apply_bin_override(.Claude, argv)
	_ = accounts_apply_argv(&g_accounts, .Claude, &argv, daemon_thread_space(d, th))
	if len(g_ask_agent_bin_override[.Claude]) == 0 && !agent_defaults_apply_argv(.Claude, &argv, context.temp_allocator) {
		_ = cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
	}
	claude_mcp_wait_argv(&argv, spec.id, claude_config_dir(), cwd) // claude_startup.odin
	rlock, cfg_dir, is_def, acc_key, wait := claude_refresh_gate_try_start(d, argv[:])
	if wait {
		a.gated = true
		claude_refresh_gate_enqueue_side_ask(d, acc_key, cfg_dir, is_def, a.thread_id, a.id, cwd, argv[:])
		return true
	}
	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")
	if diri_proc_spawn_argv_stdin(raw_data(argv), ccwd, &a.pid, &a.stdin_fd, &a.stdout_fd, &a.stderr_fd) != 0 {
		claude_refresh_lock_release(&rlock)
		a.pid, a.stdin_fd, a.stdout_fd, a.stderr_fd = -1, -1, -1, -1
		return false
	}
	if !daemon_job_send_line(a.stdin_fd, a.request) {
		claude_refresh_lock_release(&rlock)
		return false
	}
	a.refresh_lock = rlock
	return true
}

// The conversation so far, what was asked on the side before, and the question.
side_other_prompt :: proc(th: ^Store_Thread, question: string, history: json.Array, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "Someone has a side question about the conversation below, which another agent is in the middle of. Answer only the question, in words. Don't change any files and don't carry on with the work: your answer isn't part of that conversation.\n\n[The conversation so far:]\n")
	handoff_write_turns(&sb, th, 0) // agent_runner.odin
	n := 0
	for v in history {
		o := v.(json.Object) or_continue
		q, r := json_obj_str(o, "question", ""), json_obj_str(o, "response", "")
		if len(q) == 0 || len(r) == 0 do continue
		if n == 0 do strings.write_string(&sb, "\n[Asked on the side before this:]\n")
		strings.write_string(&sb, "Question: ")
		strings.write_string(&sb, q)
		strings.write_string(&sb, "\nAnswer: ")
		strings.write_string(&sb, r)
		strings.write_byte(&sb, '\n')
		n += 1
	}
	strings.write_string(&sb, "\n[The side question:]\n")
	strings.write_string(&sb, question)
	return strings.to_string(sb)
}

// Codex, Gemini or Grok, once, reading only.
@(private = "file")
side_ask_other :: proc(d: ^Daemon, a: ^Side_Ask, th: ^Store_Thread, question: string, history: json.Array) -> bool {
	if len(th.host) > 0 do return false
	spec := model_spec_by_id(a.model_id)
	spec.effort = effort_clamp(spec, a.effort)
	spec = model_resolve_for_launch(spec)
	spec.speed = a.speed
	agent_defaults_reload()
	extra := make([dynamic]string, 0, 4, context.temp_allocator)
	if spec.provider == .Codex do append(&extra, "--ephemeral") // not among Codex's own sessions
	argv := build_provider_argv(spec, "", side_other_prompt(th, question, history), context.temp_allocator, nil, extra[:], perm = .Plan)
	ask_apply_bin_override(spec.provider, argv)
	_ = accounts_apply_argv(&g_accounts, spec.provider, &argv, daemon_thread_space(d, th))
	if len(g_ask_agent_bin_override[spec.provider]) == 0 && !agent_defaults_apply_argv(spec.provider, &argv, context.temp_allocator) {
		#partial switch spec.provider {
		case .Codex:  _ = cli_resolve_local_argv(&argv, "codex", context.temp_allocator)
		case .Gemini: _ = cli_resolve_local_argv(&argv, "agy", context.temp_allocator)
		case .Grok:   _ = cli_resolve_local_argv(&argv, string(argv[0]), context.temp_allocator)
		}
	}
	cwd := daemon_thread_cwd(d, th, "")
	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")
	if diri_proc_spawn_argv(raw_data(argv), ccwd, &a.pid, &a.stdout_fd, &a.stderr_fd) != 0 {
		a.pid, a.stdout_fd, a.stderr_fd = -1, -1, -1
		return false
	}
	return true
}

// A line from one of them. True when it was the last.
@(private = "file")
side_other_line :: proc(a: ^Side_Ask, p: Agent_Provider, line: string) -> (done: bool) {
	ev, ok := parse_provider_stream_line(p, line)
	if !ok do return false
	if ev.new_block || ev.has_tool_use do a.fresh = true
	if len(ev.text_delta) > 0 {
		if a.fresh do clear(&a.text)
		a.fresh = false
		append(&a.text, ev.text_delta)
		side_why(a, "") // it went on after all
	}
	if all := len(ev.final_result_text) > 0 ? ev.final_result_text : ev.fallback_full_text; len(all) > 0 {
		clear(&a.text)
		append(&a.text, all)
	}
	if len(ev.error_text) > 0 do side_why(a, ev.error_text)
	return ev.is_done && len(ev.error_text) == 0 // Codex also says "error" as it reconnects
}

@(private = "file")
side_why :: proc(a: ^Side_Ask, why: string) {
	delete(a.why)
	a.why = strings.clone(why)
}

@(private = "file")
side_other_end :: proc(d: ^Daemon, i: int) {
	a := &d.side_asks[i]
	p := side_provider(a)
	text := strings.trim_space(string(a.text[:]))
	if len(a.why) == 0 && len(text) > 0 do side_finish(d, i, strings.clone(text, context.temp_allocator), "")
	else do side_finish(d, i, "", side_exit_words(len(a.why) > 0 ? a.why : string(a.err_buf[:]), p))
}

// A control_response from any Claude process. True when it answers a side question, also one nobody
// waits for any more.
side_daemon_response :: proc(d: ^Daemon, r: json.Object) -> bool {
	rid := json_obj_str(r, "request_id", "")
	if !strings.has_prefix(rid, SIDE_REQUEST) do return false
	id := rid[len(SIDE_REQUEST):]
	i := -1
	for &a, k in d.side_asks do if a.id == id do i = k
	if i < 0 do return true
	a := &d.side_asks[i]
	if json_obj_str(r, "subtype", "") == "success" {
		body, _ := r["response"].(json.Object)
		text := strings.trim_space(json_obj_str(body, "response", ""))
		// `synthetic`: the CLI's own words for "no answer".
		if len(text) == 0 || json_obj_bool(body, "synthetic", false) do side_finish(d, i, "", side_failed(.Claude))
		else do side_finish(d, i, text, "")
		return true
	}
	why := strings.to_lower(json_obj_str(r, "error", ""), context.temp_allocator)
	if strings.contains(why, "unsupported") || strings.contains(why, "unknown") || strings.contains(why, "not supported") {
		side_finish(d, i, "", SIDE_ASK_OLD)
	} else if !a.live || !side_ask_own(d, a) { // the session's process was ending: ask in another
		side_finish(d, i, "", side_failed(.Claude))
	}
	return true
}

// A question the session's process has not answered: it stays open for it.
side_daemon_waits :: proc(d: ^Daemon, tid: string) -> bool {
	for &a in d.side_asks do if a.live && a.thread_id == tid do return true
	return false
}

// Each loop turn.
side_daemon_tick :: proc(d: ^Daemon) {
	now := live_now_ms()
	scan: for i := 0; i < len(d.side_asks); {
		a := &d.side_asks[i]
		if now - a.started_ms > SIDE_ASK_MAX_MS {
			side_finish(d, i, "", side_failed(side_provider(a)))
			continue
		}
		if a.live {
			// Its process ended with the question unread.
			if ji := daemon_find_job(d, a.thread_id); (ji < 0 || d.jobs[ji].exited || d.jobs[ji].stdin_fd <= 0) && !side_ask_own(d, a) {
				side_finish(d, i, "", side_failed(.Claude))
				continue
			}
			i += 1
			continue
		}
		if a.gated {
			i += 1
			continue
		}
		side_read(&a.stderr_fd, &a.err_buf)
		side_read(&a.stdout_fd, &a.out_buf)
		start := 0
		p := side_provider(a)
		for {
			nl := strings.index_byte(string(a.out_buf[start:]), '\n')
			if nl < 0 do break
			line := string(a.out_buf[start:start + nl])
			start += nl + 1
			if p != .Claude {
				if !side_other_line(a, p, line) do continue
				side_other_end(d, i)
				continue scan
			}
			if !strings.contains(line, `"control_response"`) do continue
			v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			o, ok := v.(json.Object)
			if err != .None || !ok || json_obj_str(o, "type", "") != "control_response" do continue
			claude_refresh_lock_on_progress(&a.refresh_lock)
			r, _ := o["response"].(json.Object)
			n := len(d.side_asks)
			_ = side_daemon_response(d, r)
			if len(d.side_asks) < n do continue scan
		}
		if start > 0 do remove_range(&a.out_buf, 0, start)
		if a.stdout_fd < 0 {
			if p != .Claude do side_other_end(d, i)
			else do side_finish(d, i, "", side_exit_words(string(a.err_buf[:]), p))
			continue
		}
		i += 1
	}
}

@(private = "file")
side_read :: proc(fd: ^i32, buf: ^[dynamic]u8) {
	tmp: [4096]u8
	for fd^ >= 0 {
		n := diri_fd_read_nonblock(fd^, raw_data(tmp[:]), i32(len(tmp)))
		if n == 0 do break
		if n < 0 {
			diri_fd_close(fd^)
			fd^ = -1
			break
		}
		append(buf, ..tmp[:n])
	}
}

// What the CLI said as it gave up ("Not logged in · Please run /login"), when it is short enough to read.
@(private = "file")
side_exit_words :: proc(err: string, p: Agent_Provider) -> string {
	s := chat_error_clean(err)
	if len(s) == 0 || len(s) > 200 || strings.contains(s, "No conversation found") do return side_failed(p)
	return s
}

@(private = "file")
side_finish :: proc(d: ^Daemon, i: int, text, error: string) {
	a := &d.side_asks[i]
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"side_answer","thread_id":`)
	json_write_str(&sb, a.thread_id)
	strings.write_string(&sb, `,"ask_id":`)
	json_write_str(&sb, a.id)
	strings.write_string(&sb, len(error) > 0 ? `,"error":` : `,"text":`)
	json_write_str(&sb, len(error) > 0 ? error : text)
	strings.write_byte(&sb, '}')
	for &c in d.clients do if c.is_app do _ = daemon_send_line(c.fd, strings.to_string(sb))
	phone_side_take(a.thread_id, a.id, text, error) // phone_side.odin
	side_free(d, a)
	ordered_remove(&d.side_asks, i)
}

side_finish_by_id :: proc(d: ^Daemon, ask_id, text, error: string) {
	for &sa, i in d.side_asks {
		if sa.id == ask_id {
			side_finish(d, i, text, error)
			return
		}
	}
}

@(private = "file")
side_free :: proc(d: ^Daemon, a: ^Side_Ask) {
	claude_refresh_gate_cancel_pending_side_ask(d, a.id)
	if a.pid > 0 {
		if !claude_refresh_defer_kill(d, a.pid, a.refresh_lock.config_dir) {
			diri_proc_kill_group(a.pid)
			append(&d.reap_pids, a.pid)
		}
	}
	claude_refresh_lock_release(&a.refresh_lock)
	if a.stdin_fd >= 0 do daemon_job_drop_stdin(a.stdin_fd)
	if a.stdout_fd >= 0 do diri_fd_close(a.stdout_fd)
	if a.stderr_fd >= 0 do diri_fd_close(a.stderr_fd)
	delete(a.thread_id)
	delete(a.id)
	delete(a.request)
	delete(a.model_id)
	delete(a.speed)
	delete(a.text)
	delete(a.why)
	delete(a.out_buf)
	delete(a.err_buf)
}

// This daemon hands over to a newer one, which knows nothing of them.
side_daemon_end :: proc(d: ^Daemon) {
	for len(d.side_asks) > 0 do side_finish(d, 0, "", side_failed(side_provider(&d.side_asks[0])))
}

// The daemon quits.
side_daemon_drop :: proc(d: ^Daemon) {
	for &a in d.side_asks do side_free(d, &a)
	delete(d.side_asks)
	d.side_asks = nil
}
