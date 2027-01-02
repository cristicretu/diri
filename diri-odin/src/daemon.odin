package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

Daemon_Client_Conn :: struct {
	fd:       i32,
	rx_buf:   [dynamic]u8,
	tx:       [dynamic]u8, // daemon_out.odin: what the socket hasn't taken yet, from tx_pos on
	tx_pos:   int,
	tx_big:   int, // the longest line in it
	out_dead: bool,
	tail:     bool, // takes newest messages first (state_tail.odin)
	is_app:   bool, // said hello: the Diri app, not an MCP or command-line client
	waiting:  bool, // connected and said nothing yet: gets no events until it is greeted (daemon_greet.odin)
	came:     time.Tick,
	rx_seen:  int, // of rx_buf (rx_line_end)
	quiet:    bool, // gets the answers to its own lines, not what happens in every chat
	part:     string, // its get_state line: gets those chats when something happens in them (state_part.odin)
	part_sig: u64, // what it was last told of them
}

Daemon_Tool_Step_Ref :: struct {
	id_buf:   [160]u8, // Grok's are 85 long; a longer one is never found again
	id_len:   int,
	step_idx: int,
}

Daemon_Job :: struct {
	thread_id:       string,
	failed:          bool, // the last turn its agent ended, ended in an error
	thread_at:       int, // where that thread was last (store_find_thread_near)
	msg_idx:         int,
	provider:        Agent_Provider,
	model_id:        string,
	extra_args:      string, // effective extra_args key the process was started with (agent_defaults.odin)
	pid:             i32,
	stdout_fd:       i32,
	stderr_fd:       i32,
	ready:           bool, // this loop turn's poll found something to read (daemon_fleet.odin)
	out_buf:         [dynamic]u8,
	err_buf:         [dynamic]u8,
	got_text_delta:  bool,
	need_para_break: bool,
	had_tool_steps:  bool,
	turn_text_start: int,
	started_at:      i64,
	duration_ms:     i64,
	tool_steps:      [64]Daemon_Tool_Step_Ref,
	tool_step_count: int,
	stopped_by_user:     bool,
	exited:              bool,
	exit_code:           i32,
	term_at_ms:          i64, // SIGTERM sent (diri_awake_ms); still there after JOB_KILL_GRACE_MS = SIGKILL; -1 after it
	stdin_fd:            i32, // Claude stream-json stdin (prompt + permission answers); <= 0 = none
	// Turn running on a host (remote_chat.odin); pid is -1 then
	remote_host:         string,
	remote_sid:          string,
	offline_since:       i64,
	offline_said:        bool, // the chat says its host can't be reached
	remote_seen:         bool, // the host sent output: the turn runs there, connection or not
	remote_replay:       bool, // picked up after a restart: its first output starts the reply over
	remote_eof_at:       time.Tick, // `result` seen: stdin is "closed" (remote_chat.odin)
	remote_eof_kill:     bool,
	drain_only:          bool, // adopted from a handoff this build can't read: drain + reap only (daemon_handoff.odin)
	limit:               Job_Limit, // usage limit seen in this turn (usage_limit.odin)
	acp:                 ^Acp_Run, // ACP turn state (acp_driver.odin); nil for other providers
	cua_turn:            Cua_Turn, // local trace of where the turn's time went (cua_trace.odin)
	codex:               ^Codex_Run, // `codex app-server` turn state (codex_server.odin); nil otherwise
	pi:                  ^Pi_Run, // `pi --mode rpc` turn state (pi_driver.odin); nil otherwise
	live:                Live, // messages sent into the running process, background work (live_turns.odin)
	typing:              Turn_Typing, // the tool call or thinking being typed right now (turn_stream.odin)
	refresh_lock:        Claude_Refresh_Lock, // startup OAuth refresh serialization (claude_refresh_lock.odin)
}

Daemon_Title_Job :: struct {
	thread_id:    string,
	pid:          i32,
	stdout_fd:    i32,
	stderr_fd:    i32,
	out_buf:      [dynamic]u8,
	exited:       bool,
	exit_code:    i32,
	refresh_lock: Claude_Refresh_Lock, // claude_refresh_lock.odin
}

Closed_Thread_Entry :: struct {
	orig_idx: int,
	thread:   Store_Thread,
}

Daemon :: struct {
	listen_fd:      i32,
	sock_path:      string,
	state_path:     string,
	state:          Store_State,
	clients:        [dynamic]Daemon_Client_Conn,
	tail_sent:      map[string]State_Sent, // what the last broadcast said each chat's messages hash to
	jobs:           [dynamic]Daemon_Job,
	fleet:          Daemon_Fleet, // daemon_fleet.odin
	state_save:     State_Save, // state_save.odin
	agents_live_sig: u64, // agents_live.odin: the agent set agents.live last listed
	models_stamp:   u64, // phone_model.odin: the app's model cache last read by the phone picker
	title_jobs:          [dynamic]Daemon_Title_Job,
	suggest_jobs:        [dynamic]Suggest_Job, // next messages being suggested (suggest_claude.odin)
	bg_compacts:         [dynamic]Bg_Compact_Job, // non-blocking Claude background compactions (bg_compaction.odin)
	bg_compact_attempts: [dynamic]Bg_Compact_Attempt, // last failed cut-point per thread (bg_compaction.odin)
	side_asks:           [dynamic]Side_Ask, // questions on the side, not answered yet (side_chat_daemon.odin)
	prewarm:        Daemon_Prewarm, // standby local Claude/Gemini/Codex process while user types (daemon_prewarm.odin)
	refresh_gate:   Claude_Refresh_Gate, // non-blocking Claude OAuth refresh serialization (claude_refresh_lock.odin)
	save_trouble:   Save_Trouble, // what the apps were told (save_keep.odin)
	rest:           Daemon_Rest, // quits when the app is closed and nothing is left to do (daemon_rest.odin)
	queue_pump_ms:  i64, // followup_queue.odin
	reap_pids:      [dynamic]i32,                  // Superseded steer PIDs reaped asynchronously without blocking
	reap_hard:      [dynamic]Reap_Due,             // of those, replaced agents that get SIGKILL if SIGTERM didn't end them
	closed_undo:    [dynamic]Closed_Thread_Entry, // Undo stack for closed sessions (⌘Z / ⌘⇧T!)
	closed_redo:    [dynamic]string,              // Redo stack of restored thread IDs (⌘⇧Z!)
	events:         Event_Engine,                 // Pine-inspired Reactive Event Engine
	next_seq:       i64,
	quit_requested: bool,
	sleep:          Sleep_Watch, // sleep_watch.odin
	look:           Remote_Look, // remote_look.odin
	exe_path:       string, // realpath of this daemon's binary (daemon_handoff.odin)
	build_id:       string, // LC_UUID of this daemon's binary
	journal:        Daemon_Journal, // durable conversation journal (thread_journal.odin)
	turn_resume:    Daemon_Turn_Resume, // crash/reboot/OOM/update auto-resume journal (turn_resume.odin)
	schedules:      Sched_Engine,   // scheduled tasks (schedules_daemon.odin)
	d1:             D1_Takeover,    // Diri 1.0's schedules move here when it closes (diri1_takeover.odin)
	t3:             T3_Daemon,      // chats brought over from T3 Code (t3_import.odin)
	keep_awake:     Keep_Awake,     // Settings › General › Prevent sleep while running (keep_awake.odin)
	fam_gen:        u32,            // last terminal list sent to clients (term_family.odin)
	proc_res:       Proc_Res_Daemon, // per-session process tree resource monitor (proc_resources.odin)
}

daemon_title_job_destroy :: proc(j: ^Daemon_Title_Job) {
	claude_refresh_lock_release(&j.refresh_lock)
	if j.stdout_fd >= 0 do diri_fd_close(j.stdout_fd)
	if j.stderr_fd >= 0 do diri_fd_close(j.stderr_fd)
	delete(j.thread_id)
	delete(j.out_buf)
	j^ = {stdout_fd = -1, stderr_fd = -1}
}

// Instant provisional title before async LLM rename completes: strips raw URLs & newlines cleanly!
clean_provisional_title :: proc(prompt: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	saw_slack := false
	saw_pr := false
	saw_url := false

	rest := strings.trim_space(prompt_preview(prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(prompt))))))
	i := 0
	prev_sp := true
	for i < len(rest) && strings.builder_len(sb) < 56 {
		// Skip raw http(s):// URLs so sidebar doesn't show "fix this https://anaralabsteam.slack.c..."
		if strings.has_prefix(rest[i:], "http://") || strings.has_prefix(rest[i:], "https://") {
			j := i
			for j < len(rest) && rest[j] > ' ' {
				j += 1
			}
			u := rest[i:j]
			if strings.contains(u, "slack.com/") do saw_slack = true
			else if strings.contains(u, "github.com/") && strings.contains(u, "/pull/") do saw_pr = true
			else do saw_url = true
			i = j
			continue
		}
		b := rest[i]
		if b == '\r' || b == '\n' || b == '\t' || b == ' ' {
			if !prev_sp && strings.builder_len(sb) > 0 {
				strings.write_byte(&sb, ' ')
				prev_sp = true
			}
		} else if b >= 0x20 {
			strings.write_byte(&sb, b)
			prev_sp = false
		}
		i += 1
	}

	cleaned := strings.trim_space(strings.to_string(sb))
	// Strip trivial filler phrases when a Slack/PR link was the actual subject
	low := strings.to_lower(cleaned, context.temp_allocator)
	if len(cleaned) == 0 || low == "fix this" || low == "fix this and this" || low == "check this" || low == "look at this" {
		if saw_slack do return strings.clone("Slack thread follow-up", allocator)
		if saw_pr do return strings.clone("Pull request review", allocator)
		if saw_url do return strings.clone("Link investigation", allocator)
		return strings.clone("New thread", allocator)
	}
	return strings.clone(cleaned, allocator)
}

sanitize_generated_title :: proc(raw: string, allocator := context.temp_allocator) -> (string, bool) {
	// Take first non-empty line, strip surrounding quotes/markdown/trailing punctuation
	rest := raw
	chosen := ""
	for line in strings.split_lines_iterator(&rest) {
		tr := strings.trim_space(line)
		if len(tr) == 0 do continue
		chosen = tr
		break
	}
	if len(chosen) == 0 do return "", false
	chosen = strings.trim_left(chosen, "#*- \"'`")
	chosen = strings.trim_right(chosen, " *\"'`.,:;!?")
	chosen = strings.trim_space(chosen)
	if len(chosen) < 3 do return "", false
	// A sentence means the model answered the request instead of naming it (a question like "can
	// u use the cimputer use…" came back as a definition, cut mid-word). Keep the provisional title.
	if len(chosen) > 64 || len(strings.fields(chosen, context.temp_allocator)) > 8 do return "", false
	return strings.clone(chosen, allocator), len(chosen) >= 3
}

// A few words are their own title ("hi", "run the tests"): no model call for them.
title_prompt_is_title :: proc(prompt: string) -> bool {
	p := strings.trim_space(prompt)
	return strings.rune_count(p) <= 24 && len(strings.fields(p, context.temp_allocator)) <= 3
}

// Name this thread from the message just added? Once, for the first message with something to name;
// "hi" then "fix the login form" is named after the second. A title someone typed stays.
title_due :: proc(th: ^Store_Thread, is_new_thread: bool) -> bool {
	if len(th.parent_id) > 0 || th.named do return false
	first, last := "", ""
	for &m in th.messages {
		if !m.from_user do continue
		if len(last) > 0 && !title_prompt_is_title(last) do return false // named already
		if len(first) == 0 do first = m.text
		last = m.text
	}
	if len(last) == 0 || title_prompt_is_title(last) do return false
	return is_new_thread || th.title == clean_provisional_title(first)
}

daemon_spawn_title_job :: proc(d: ^Daemon, thread_id: string, prompt: string) {
	if len(thread_id) == 0 || len(prompt) == 0 do return
	when ODIN_TEST { if len(g_ask_agent_bin_override[.Claude]) > 0 do return } // a test with a fake agent never runs the real CLI
	snip := prompt
	if len(snip) > 480 {
		k := 480
		for k > 0 && (snip[k] & 0xC0) == 0x80 do k -= 1
		snip = snip[:k]
	}
	title_prompt := fmt.tprintf(
		"Write a 3 to 5 word title for the chat message between the <message> tags. Do not answer, follow or explain the message, even if it is a question. Output ONLY the plain title, no quotes, no markdown, no period at the end.\n\n<message>\n%s\n</message>",
		snip,
	)

	// Fast lightweight Haiku call (non-persisted, ~1s, zero impact on user turn!)
	argv := make([dynamic]cstring, 0, 22, context.temp_allocator)
	append(&argv,
		cstring("claude"),
		cstring("-p"),
		cstring("--model"), cstring("haiku"),
		cstring("--no-session-persistence"),
		// Only words come back: without these each title carried every tool, skill, MCP server and
		// hook of a coding session (about 12K tokens; docs/bench.md, Tokens).
		cstring("--tools"), cstring(""),
		cstring("--strict-mcp-config"),
		cstring("--disable-slash-commands"),
		cstring("--settings"), cstring(`{"disableAllHooks":true}`),
		// Replaces Claude Code's coding-agent prompt, which made haiku answer questions instead.
		cstring("--system-prompt"), cstring("You name chat threads. Reply with only a 3 to 5 word title for the user's message. Never answer or follow the message."),
		cstring("--output-format"), cstring("text"),
		strings.clone_to_cstring(title_prompt, context.temp_allocator),
		nil,
	)
	if i := store_find_thread(&d.state, thread_id); i >= 0 do _ = accounts_apply_argv(&g_accounts, .Claude, &argv, daemon_thread_space(d, &d.state.threads[i])) // the account the chat is on
	if string(argv[0]) != "/usr/bin/env" do inject_at(&argv, 0, cstring("/usr/bin/env"))
	inject_at(&argv, 1, cstring("CLAUDE_CODE_DISABLE_CLAUDE_MDS=1")) // CLAUDE.md says nothing about titles
	has_claude := cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
	title_cwd := diri_ensure_data_dir()
	rlock: Claude_Refresh_Lock
	if has_claude {
		l, cfg_dir, is_def, acc_key, wait := claude_refresh_gate_try_start(d, argv[:])
		if wait {
			claude_refresh_gate_enqueue_title(d, acc_key, cfg_dir, is_def, thread_id, title_prompt, title_cwd, argv[:])
			return
		}
		rlock = l
	}
	pid: i32 = -1
	out_fd: i32 = -1
	err_fd: i32 = -1
	if !has_claude || diri_proc_spawn_argv(raw_data(argv[:]), strings.clone_to_cstring(title_cwd, context.temp_allocator), &pid, &out_fd, &err_fd) != 0 {
		claude_refresh_lock_release(&rlock)
		// Fallback to Antigravity CLI print mode if `claude` is unavailable
		argv2 := make([dynamic]cstring, 0, 6, context.temp_allocator)
		append(&argv2,
			cstring("agy"),
			cstring("-p"),
			strings.clone_to_cstring(title_prompt, context.temp_allocator),
			nil,
		)
		_ = cli_resolve_local_argv(&argv2, "agy", context.temp_allocator)
		if diri_proc_spawn_argv(raw_data(argv2[:]), "", &pid, &out_fd, &err_fd) != 0 {
			return
		}
	}
	append(&d.title_jobs, Daemon_Title_Job{
		thread_id    = strings.clone(thread_id),
		pid          = pid,
		stdout_fd    = out_fd,
		stderr_fd    = err_fd,
		refresh_lock = rlock,
	})
}

daemon_job_destroy :: proc(j: ^Daemon_Job) {
	claude_refresh_lock_release(&j.refresh_lock)
	daemon_job_drop_stdin(j.stdin_fd) // daemon_out.odin
	if j.stdout_fd >= 0 do diri_fd_close(j.stdout_fd)
	if j.stderr_fd >= 0 do diri_fd_close(j.stderr_fd)
	delete(j.thread_id)
	delete(j.model_id)
	delete(j.extra_args)
	delete(j.out_buf)
	delete(j.err_buf)
	delete(j.remote_host)
	delete(j.remote_sid)
	live_destroy(&j.live)
	delete(j.typing.buf)
	acp_run_free(j)
	codex_server_run_free(j)
	pi_run_free(j)
	j^ = {stdout_fd = -1, stderr_fd = -1}
}

daemon_send_line :: proc(fd: i32, line: string) -> bool {
	if fd < 0 do return false
	if ok, handled := daemon_out_try_send(fd, line); handled do return ok // daemon_out.odin
	bytes := transmute([]u8)line
	if diri_fd_write_all(fd, raw_data(bytes), i32(len(bytes))) != 0 do return false
	nl := u8('\n')
	return diri_fd_write_all(fd, &nl, 1) == 0
}

daemon_broadcast_line :: proc(d: ^Daemon, line: string) {
	// Never removes clients here (callers may be iterating them); daemon_out_reap closes the
	// dead ones at the end of the loop turn.
	for &c in d.clients do if daemon_client_hears(&c) do _ = daemon_send_line(c.fd, line)
	phone_on_broadcast(d, line) // phone_net.odin
}

daemon_build_state_event :: proc(d: ^Daemon, allocator := context.temp_allocator, tail: ^State_Tail = nil) -> string {
	@(static) last: [2]int // the size of the last one: a state grown by doubling leaves twice its size behind
	sb: strings.Builder
	strings.builder_init(&sb, 0, last[int(tail != nil)] * 9 / 8 + 4096, allocator)
	defer last[int(tail != nil)] = strings.builder_len(sb)
	strings.write_string(&sb, "{\"ev\":\"state\",\"state\":")
	for &t in d.state.threads do live_sync_thread(d, &t) // live_turns.odin
	store_state_write_json(&sb, &d.state, true, for_clients = true, tail = tail)
	strings.write_string(&sb, `,"chat_project":true`) // set_thread_group also changes cwd (chat_project.odin)
	store_problems_write(&sb) // store_notice.odin
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

daemon_broadcast_state :: proc(d: ^Daemon) {
	fleet_doing(&d.fleet.state) // daemon_fleet.odin
	// Built only for who is listening: apps take what changed, the rest take everything.
	full, tail: string
	for &c in d.clients {
		if !daemon_client_hears(&c) do continue
		if c.tail {
			if len(tail) == 0 do tail = daemon_build_state_event(d, tail = &State_Tail{sent = &d.tail_sent})
			_ = daemon_send_line(c.fd, tail)
		} else {
			if len(full) == 0 do full = daemon_build_state_event(d)
			_ = daemon_send_line(c.fd, full)
		}
	}
	daemon_state_part_tell(d) // state_part.odin
	phone_on_broadcast(d, `{"ev":"state"}`) // phone_net.odin: it reads the state itself
}

daemon_build_events_state_event :: proc(d: ^Daemon, ev_name := "events_state", allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "{\"ev\":")
	json_write_str(&sb, ev_name)
	strings.write_string(&sb, ",\"events\":")
	events_build_state_payload_json(&d.events, &sb)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

daemon_broadcast_events_state :: proc(d: ^Daemon) {
	line := daemon_build_events_state_event(d, "events_state", context.temp_allocator)
	daemon_broadcast_line(d, line)
}

daemon_save_events_config :: proc(d: ^Daemon) {
	if len(d.events.config_path) > 0 {
		_ = events_config_save_atomic(d.events.config_path, &d.events.config)
	}
}

daemon_broadcast_delta :: proc(d: ^Daemon, thread_id: string, msg_idx: int, text: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"delta\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, ",\"msg_idx\":%d,\"text\":", msg_idx)
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_broadcast_replace_text :: proc(d: ^Daemon, thread_id: string, msg_idx: int, text: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"replace_text\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, ",\"msg_idx\":%d,\"text\":", msg_idx)
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

// `m` carries the step's kind (work_log.odin); clients that predate it ignore the key.
daemon_broadcast_step :: proc(d: ^Daemon, thread_id: string, msg_idx: int, step: string, meta := Step_Meta{}) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"step\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, ",\"msg_idx\":%d,\"step\":", msg_idx)
	json_write_str(&sb, step)
	daemon_write_meta_key(&sb, meta)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_broadcast_replace_step :: proc(d: ^Daemon, thread_id: string, msg_idx, step_idx: int, step: string, meta := Step_Meta{}) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"replace_step\",\"thread_id\":")
	json_write_str(&sb, thread_id)
	fmt.sbprintf(&sb, ",\"msg_idx\":%d,\"step_idx\":%d,\"step\":", msg_idx, step_idx)
	json_write_str(&sb, step)
	daemon_write_meta_key(&sb, meta)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_write_meta_key :: proc(sb: ^strings.Builder, meta: Step_Meta) {
	buf: [32]u8
	if tok := step_meta_token(meta, buf[:]); len(tok) > 0 {
		strings.write_string(sb, ",\"m\":")
		json_write_str(sb, tok)
	}
}

daemon_broadcast_split_pane :: proc(d: ^Daemon, direction, session_id, target_session_id: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"split_pane\",\"direction\":")
	json_write_str(&sb, len(direction) > 0 ? direction : "right")
	strings.write_string(&sb, ",\"session_id\":")
	json_write_str(&sb, session_id)
	strings.write_string(&sb, ",\"target_session_id\":")
	json_write_str(&sb, target_session_id)
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_broadcast_open_tool_tab :: proc(d: ^Daemon, kind, url, note_id, title, split, target_session_id: string, reuse := false, tab := "") {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"open_tool_tab\",\"kind\":")
	json_write_str(&sb, kind)
	strings.write_string(&sb, ",\"url\":")
	json_write_str(&sb, url)
	strings.write_string(&sb, ",\"note_id\":")
	json_write_str(&sb, note_id)
	strings.write_string(&sb, ",\"title\":")
	json_write_str(&sb, title)
	strings.write_string(&sb, ",\"split\":")
	json_write_str(&sb, len(split) > 0 ? split : "right")
	strings.write_string(&sb, ",\"target_session_id\":")
	json_write_str(&sb, target_session_id)
	if reuse {
		strings.write_string(&sb, ",\"reuse\":true,\"tab\":")
		json_write_str(&sb, tab)
	}
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_broadcast_done :: proc(d: ^Daemon, t: ^Store_Thread, msg_idx: int) {
	tool_detail_flush_thread(t.id) // persist tool sidecar details at turn end (tool_details.odin)
	wsecs := 0
	if msg_idx >= 0 && msg_idx < len(t.messages) {
		wsecs = t.messages[msg_idx].worked_secs
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"done\",\"thread_id\":")
	json_write_str(&sb, t.id)
	live_sync_thread(d, t) // live_turns.odin
	fmt.sbprintf(&sb, ",\"msg_idx\":%d,\"worked_secs\":%d,\"background\":%v,\"only_commands\":%v,\"error\":", msg_idx, wsecs, t.background, t.only_commands)
	json_write_str(&sb, t.last_error)
	strings.write_string(&sb, ",\"claude_sid\":")
	json_write_str(&sb, t.claude_sid)
	strings.write_string(&sb, ",\"codex_sid\":")
	json_write_str(&sb, t.codex_sid)
	strings.write_string(&sb, ",\"gemini_sid\":")
	json_write_str(&sb, t.gemini_sid)
	if len(t.grok_sid) > 0 {
		strings.write_string(&sb, ",\"grok_sid\":")
		json_write_str(&sb, t.grok_sid)
	}
	strings.write_string(&sb, ",\"last_provider\":")
	json_write_str(&sb, provider_wire(t.last_provider))
	if len(t.parent_id) > 0 && msg_idx >= 0 && msg_idx < len(t.messages) {
		reply := t.messages[msg_idx].text
		if len(reply) > 16384 do reply = reply[:16384]
		strings.write_string(&sb, ",\"reply\":")
		json_write_str(&sb, reply)
	}
	limit_write_thread_json(&sb, t) // usage_limit.odin
	turn_resume_write_thread_json(&sb, t) // turn_resume.odin
	pr_link_write_thread_json(&sb, t) // pr_watch.odin
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_find_job :: proc(d: ^Daemon, thread_id: string) -> int {
	for &j, idx in d.jobs {
		if j.thread_id == thread_id do return idx
	}
	return -1
}

// How long an agent gets to end after SIGTERM. A frozen one (seen with Codex's app-server) ignores
// it and, while it lives, holds its conversation: Codex refuses a new app-server on that thread.
JOB_KILL_GRACE_MS :: i64(3000)

// SIGTERM now, SIGKILL from daemon_job_term_tick if it is still there after the grace.
daemon_job_term :: proc(job: ^Daemon_Job) {
	if job.pid <= 0 || job.exited || len(job.remote_host) > 0 do return
	diri_proc_kill_group(job.pid)
	if job.term_at_ms == 0 do job.term_at_ms = diri_awake_ms()
}

// Every loop turn, per job: one compare unless a SIGTERM is pending. The pid is still this job's:
// it is reaped (exited) only by this loop.
daemon_job_term_tick :: proc(job: ^Daemon_Job) {
	if job.term_at_ms <= 0 || job.exited || job.pid <= 0 do return
	if diri_awake_ms() - job.term_at_ms < JOB_KILL_GRACE_MS do return
	diri_proc_kill_group_hard(job.pid)
	job.term_at_ms = -1
}

Reap_Due :: struct {
	pid:   i32,
	at_ms: i64, // diri_awake_ms when it gets SIGKILL
}

// A replaced agent sent SIGTERM and left to reap_pids: SIGKILL when the grace is up.
daemon_reap_hard_later :: proc(d: ^Daemon, pid: i32) {
	for r in d.reap_hard do if r.pid == pid do return
	append(&d.reap_hard, Reap_Due{pid, diri_awake_ms() + JOB_KILL_GRACE_MS})
}

daemon_reap_hard_tick :: proc(d: ^Daemon) {
	if len(d.reap_hard) == 0 do return
	now := diri_awake_ms()
	i := 0
	for i < len(d.reap_hard) {
		r := d.reap_hard[i]
		waiting := false
		for p in d.reap_pids do if p == r.pid {waiting = true; break}
		if waiting && now < r.at_ms {
			i += 1
			continue
		}
		// Not waiting = reaped: the pid may be someone else's now, so no signal.
		if waiting do diri_proc_kill_group_hard(r.pid)
		unordered_remove(&d.reap_hard, i)
	}
}

daemon_stop_thread :: proc(d: ^Daemon, thread_id: string) {
	reflex_sidecar_abort_for_thread(thread_id)
	bg_compact_cancel(d, thread_id) // bg_compaction.odin
	_ = claude_refresh_gate_cancel_pending_turn(d, thread_id, mark_stopped = true)
	ji := daemon_find_job(d, thread_id)
	if ji >= 0 {
		d.jobs[ji].stopped_by_user = true
		if ti := store_find_thread(&d.state, thread_id); ti >= 0 && d.state.threads[ti].running do d.state.threads[ti].stopped = true
		if len(d.jobs[ji].remote_host) > 0 {
			remote_chat_kill(d.jobs[ji].remote_host, d.jobs[ji].remote_sid)
			d.jobs[ji].exited = true
			d.jobs[ji].exit_code = -1
		} else if d.jobs[ji].exited {
			// Already reaped, only its pipes are draining: the pid may belong to another process now.
		} else if !acp_job_cancel(d, &d.jobs[ji]) && !codex_server_job_cancel(d, &d.jobs[ji]) && !pi_job_cancel(d, &d.jobs[ji]) { // session/cancel, turn/interrupt, abort first
			daemon_job_term(&d.jobs[ji])
		}
	}
	if ti := store_find_thread(&d.state, thread_id); ti >= 0 {
		if auto_resume_let_go(&d.state.threads[ti]) {
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		limit_daemon_let_go(d, ti) // usage_limit.odin
	}
	turn_resume_on_stop(d, thread_id) // turn_resume.odin: explicit user Stop never auto-resumes
	group_waits_stop(&d.state, thread_id) // group_wait.odin
	group_stop_children(d, thread_id) // tagged agents replying in this conversation (group_chat.odin)
	// Replies still coming for its agent wait for the person's next message (group_chat.odin).
	if ti := store_find_thread(&d.state, thread_id); ti >= 0 {
		d.state.threads[ti].relay_held = true
		daemon_queue_on_stop(&d.state.threads[ti]) // followup_queue.odin
	}
}

// Immediately supersedes a running job for live Steering:
// kills the old process group, detaches its pipes & removes it from `d.jobs` immediately
// so its exit can NEVER clobber the newly launched steering turn's `running = true` state,
// and queues its PID for async non-blocking reaping (zero zombies!).
daemon_supersede_active_job :: proc(d: ^Daemon, thread_id: string, mark_steered := true) -> bool {
	ji := daemon_find_job(d, thread_id)
	if ji < 0 {
		return claude_refresh_gate_cancel_pending_turn(d, thread_id, mark_steered = mark_steered)
	}
	job := &d.jobs[ji]
	if mark_steered && !(job.live.warm && job.live.idle) do bg_compact_cancel(d, thread_id) // bg_compaction.odin
	tidx := store_find_thread(&d.state, thread_id)
	// Retiring an idle process (e.g. on a project move) leaves its completed reply alone.
	if mark_steered && !job.live.idle && tidx >= 0 && job.msg_idx >= 0 && job.msg_idx < len(d.state.threads[tidx].messages) {
		msg := &d.state.threads[tidx].messages[job.msg_idx]
		if job.started_at > 0 && msg.worked_secs <= 0 {
			elapsed := int(diri_now_unix() - job.started_at)
			if elapsed > 0 || len(msg.steps) > 0 {
				msg.worked_secs = max(1, elapsed)
			}
		}
		if len(strings.trim_space(msg.text)) == 0 {
			delete(msg.text)
			msg.text = strings.clone(STEERED_TEXT)
		}
	}
	if len(job.remote_host) > 0 do remote_chat_kill(job.remote_host, job.remote_sid)
	// A local job marked exited was reaped and its pid may belong to another process now (a remote
	// job's local pid is not reaped until it finishes).
	if job.pid > 0 && (!job.exited || len(job.remote_host) > 0) {
		if job.codex != nil && job.live.idle && len(job.remote_host) == 0 && len(job.live.children) == 0 && !codex_server_holds_open(job) {
			// An idle app-server (e.g. running thread/sample) holds an exclusive thread-store
			// writer lock; SIGTERM can wait seconds on MCP/HTTP teardown, blocking immediate resume.
			diri_proc_kill_group_hard(job.pid)
		}
		diri_proc_kill_group(job.pid)
		ec: i32 = 0
		if diri_proc_wait_nonblock(job.pid, &ec) == 0 {
			append(&d.reap_pids, job.pid)
			if len(job.remote_host) == 0 do daemon_reap_hard_later(d, job.pid)
		}
	}
	acp_job_withdraw(d, job)
	codex_server_job_withdraw(d, job)
	pi_job_withdraw(d, job)
	ask_on_job_gone(d, job)
	daemon_job_destroy(job)
	ordered_remove(&d.jobs, ji)
	return true
}


// True when parent user message at `idx` already targeted `child_id` (single or multi-tag).
@(private = "file")
mention_user_msg_targeted_child :: proc(parent: ^Store_Thread, idx: int, child_id: string) -> bool {
	if len(child_id) == 0 || idx < 0 || idx >= len(parent.messages) do return false
	m := &parent.messages[idx]
	if m.mention.child_thread_id == child_id do return true
	if !m.from_user || !m.mention.is_cross_agent do return false
	for k := idx + 1; k < len(parent.messages) && group_is_block(&parent.messages[k]); k += 1 {
		if parent.messages[k].mention.child_thread_id == child_id do return true
	}
	return false
}

// What a tagged agent is told in front of its task (group_wait.odin has the parts):
// - its first time: the last 8 messages of the chat, so `@Claude do this` knows what "this" is. The
//   newest reply whole, as far as it fits, older ones shortened; no steps, no agent_only reports;
// - later: only what has settled since (`pending_idxs`: replies that were still coming last time);
//   never its own replies, nor the messages it was tagged in;
// - who has not answered yet: this chat's own agent in the middle of a turn, other tagged agents, and
//   `peers`, tagged in this very message;
// - `raw_prompt` unchanged when there is none of that, so `--resume` and live sessions stay cached.
// `asked_by_agent`: the chat's own agent tags it from inside its turn. It is busy because of this.
build_mention_context_prompt :: proc(
	parent: ^Store_Thread,
	child_id: string,
	synced_count: int,
	raw_prompt: string,
	allocator := context.temp_allocator,
	pending_idxs: []int = nil,
	out_pending: ^[dynamic]int = nil,
	peers: []Group_Peer = nil,
	s: ^Store_State = nil,
	asked_by_agent := false,
	tools := true,
) -> (cli_prompt: string, new_synced_count: int) {
	if out_pending != nil do clear(out_pending)
	if parent == nil do return raw_prompt, 0
	total := len(parent.messages)

	is_first_sync := synced_count <= 0
	live_main := parent.running ? group_live_idx(parent) : -1
	start_idx := is_first_sync ? max(0, total - 8) : clamp(synced_count, 0, total)
	child: ^Store_Thread
	if s != nil do if ci := store_find_thread(s, child_id); ci >= 0 do child = &s.threads[ci]

	idxs := make([dynamic]int, 0, 16, context.temp_allocator)
	// Before those, only who is still working and what was still coming last time.
	for &m, i in parent.messages[:start_idx] do if m.mention.pending || i == live_main || slice.contains(pending_idxs, i) do append(&idxs, i)
	for i in start_idx ..< total do append(&idxs, i)

	said := make([dynamic]int, 0, len(idxs), context.temp_allocator)
	open := make([dynamic]Group_Open, 0, 4, context.temp_allocator)
	last_reply := -1
	group_open_waits(s, child, &open)
	for i in idxs {
		m := &parent.messages[i]
		if group_agent_only(m) || mention_user_msg_targeted_child(parent, i, child_id) do continue
		if m.mention.pending || i == live_main {
			if out_pending != nil && !slice.contains(out_pending[:], i) do append(out_pending, i)
			if m.mention.pending do group_open_add(&open, group_open_block(m))
			else if !asked_by_agent do group_open_add(&open, {id = parent.id, label = model_spec_by_id(len(m.model_id) > 0 ? m.model_id : parent.model_id).label, since = m.started_at})
			continue
		}
		if !m.from_user && m.text == STEERED_TEXT do continue
		if len(strings.trim_space(m.text)) == 0 && !m.mention.failed do continue
		append(&said, i)
		if !m.from_user do last_reply = i
	}
	lines := make([dynamic]Group_Line, 0, len(said), context.temp_allocator)
	for i in said {
		m := &parent.messages[i]
		append(&lines, group_line(parent, m, m.from_user ? GROUP_PROMPT_MAX : i == last_reply ? GROUP_REPLY_MAX : GROUP_OLD_MAX))
	}
	for p in peers do group_open_add(&open, {id = p.id, label = p.label, peer = true})

	return group_prompt_join(
		is_first_sync ? "[Shared conversation context from parent thread:]\n" : "[New parent conversation updates since your last turn:]\n",
		group_excerpt(lines[:], GROUP_CHILD_MAX, parent.id, tools),
		group_open_text(s, child, open[:], tools),
		"[Task for you:]\n", raw_prompt, allocator,
	), total
}

// A turn's two messages, the person's and the reply to fill, and what it changes on the thread.
// On disk before state.json and before the agent sees it. `open` = the reply starts now; otherwise
// the agent is still on an earlier one (live_turns.odin). Returns the reply's index.
// `prompt_at` >= 0: the turn answers a message already in the chat (a reply from a session this
// agent asked, group_chat.odin), so no message of the person's is added.
daemon_append_turn :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, prompt, req_cwd: string, attachments: []string, mention: Message_Mention_Info, open: bool, prompt_at := -1, from_note := false) -> int {
	delete(th.model_id)
	th.model_id = strings.clone(spec.id)
	chat_effort_pin(th, spec) // chat_effort.odin
	if len(req_cwd) > 0 && th.cwd != req_cwd && !th.cwd_fixed {
		delete(th.cwd)
		th.cwd = strings.clone(req_cwd)
	}
	delete(th.last_error)
	th.last_error = ""
	th.gemini_retrying = false
	limit_on_launch(th) // usage_limit.odin
	auto_resume_on_launch(th) // auto_resume.odin
	now := diri_now_unix()
	th.updated_at = now
	if len(th.title) == 0 {
		th.title = clean_provisional_title(prompt, context.allocator)
	}

	// Remember user's chosen default model for root threads
	if len(th.parent_id) == 0 && d.state.prefs.default_model != spec.id {
		delete(d.state.prefs.default_model)
		d.state.prefs.default_model = strings.clone(spec.id)
	}

	prompt_at := prompt_at
	if prompt_at < 0 || prompt_at >= len(th.messages) {
		user_msg := Store_Message{
			from_user = true,
			model_id  = strings.clone(spec.id),
			text      = strings.clone(prompt),
			mention   = mention,
			from_note = from_note,
		}
		for att in attachments {
			if len(att) > 0 do append(&user_msg.attachments, strings.clone(att))
		}
		user_msg.att_refs = att_refs_for(user_msg.text, len(user_msg.attachments)) // inline_images.odin
		append(&th.messages, user_msg)
		prompt_at = len(th.messages) - 1
	}
	append(&th.messages, Store_Message{
		from_user  = false,
		model_id   = strings.clone(spec.id),
		text       = strings.clone(""),
		started_at = now,
	})
	msg_idx := len(th.messages) - 1
	journal_daemon_turn_begin(d, th, prompt_at, msg_idx, open)
	return msg_idx
}

// Journal id of the message a reply answers: the reply's own id without ".a" (journal_daemon_turn_begin).
// Not always the message before it: a turn can answer a reply posted earlier in the chat.
turn_prompt_key :: proc(th: ^Store_Thread, msg_idx: int) -> string {
	if msg_idx < 0 || msg_idx >= len(th.messages) do return ""
	return strings.clone(strings.trim_suffix(th.messages[msg_idx].jid, ".a"), context.temp_allocator)
}

// A moved chat owns its folder. Otherwise: explicit cwd -> saved folder -> project -> none.
daemon_thread_cwd :: proc(d: ^Daemon, th: ^Store_Thread, req_cwd: string) -> string {
	if th.cwd_fixed && len(th.cwd) > 0 do return th.cwd
	if len(req_cwd) > 0 do return req_cwd
	if len(th.cwd) > 0 do return th.cwd
	if th.group_idx >= 0 && th.group_idx < len(d.state.groups) do return d.state.groups[th.group_idx].path
	return ""
}

// The tools a local turn starts with: Diri's MCP server, and computer use when it is installed.
daemon_turn_tool_args :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec) -> (inj: Mcp_Inject_Result, extra: [dynamic]string) {
	// Inject Diri MCP + optional Computer Use MCP args seamlessly!
	inj = mcp_inject_env_and_args(
		mcp_target_from_provider(spec.provider),
		Mcp_Inject_Spec{
			sock_path         = d.sock_path,
			session_id        = th.id,
			parent_session_id = th.parent_id,
		},
		true,
		context.temp_allocator,
	)
	extra = make([dynamic]string, 0, len(inj.extra_args) + 4, context.temp_allocator)
	for ea in inj.extra_args do append(&extra, ea)
	if spec.provider == .Claude do plugin_skill_args(&extra, .Claude) // plugin_agents.odin

	// Also inject Diri Computer Use MCP automatically if cua-driver is installed!
	if bin_path, found := computer_use_discover_binary("", context.temp_allocator); found && len(bin_path) > 0 {
		fast_exec := model_is_fast_executor(spec.id, spec.effort)
		switch spec.provider {
		case .Claude:
			if cua_json, ok_j := computer_use_mcp_config_json(bin_path, .Claude, "", "", context.temp_allocator); ok_j {
				cua_json = cua_mcp_config_for_thread(cua_json, th.id, d.sock_path, th.title, fast_worker = fast_exec) // cua_ask.odin
				if written, ok := mcp_write_config_file_atomic(
					mcp_default_inject_dir(context.temp_allocator),
					cua_mcp_config_name(th.id),
					cua_json,
					context.temp_allocator,
				); ok {
					append(&extra, "--mcp-config")
					append(&extra, written)
				}
			}
		case .Codex:
			if cua_args, ok_c := computer_use_codex_cli_flags(bin_path, context.temp_allocator, th.id, d.sock_path, th.title, "Codex", fast_exec); ok_c {
				for ca in cua_args do append(&extra, ca)
			}
		case .Gemini: // `agy acp`: MCP servers go in session/new, like .Acp (gemini_acp.odin)
		case .Grok:   // `grok agent stdio` / `cursor-agent acp`: MCP servers go in session/new (grok_build.odin)
		case .Acp: // MCP servers go in session/new (acp_driver.odin)
		}
	}
	return
}

// Windows already checks the requested directory in CreateProcessW.
daemon_spawn_turn_child :: proc(argv: [^]cstring, cwd: cstring, pid, in_fd, out_fd, err_fd: ^i32, require_cwd: bool) -> i32 {
	when ODIN_OS != .Windows {
		if require_cwd do return diri_proc_spawn_in_project(argv, cwd, pid, in_fd, out_fd, err_fd)
	}
	if in_fd != nil do return diri_proc_spawn_argv_stdin(argv, cwd, pid, in_fd, out_fd, err_fd)
	return diri_proc_spawn_argv(argv, cwd, pid, out_fd, err_fd)
}

daemon_launch_thread_turn :: proc(
	d: ^Daemon,
	tidx: int,
	spec: Model_Spec,
	prompt: string,
	req_cwd: string,
	attachments: []string,
	is_new_thread: bool,
	user_mention: Message_Mention_Info = {},
	cli_prompt_override: string = "",
	turn_by: string = "", // the session that starts it (term_family.odin)
	prompt_at := -1, // daemon_append_turn
	defer_sync := false, // batch caller saves/broadcasts once after fan-out (group_chat.odin)
	from_note := false, // a reviewed note excerpt, not composer markup
) {
	if tidx < 0 || tidx >= len(d.state.threads) do return
	th := &d.state.threads[tidx]
	fam_turn_started(th, turn_by)
	t3_turn_starts(d, th) // t3_import.odin
	if daemon_find_job(d, th.id) >= 0 || claude_refresh_gate_has_pending_turn(d, th.id) {
		_ = daemon_supersede_active_job(d, th.id)
	}
	chat_project_follow_parent(d, th, req_cwd) // chat_project.odin
	plugins_daemon_sync(d) // plugin_agents.odin

	// Build effective prompt BEFORE appending the new user+assistant messages!
	// Uses `cli_prompt_override` (e.g. cache-efficient parent context delta) when set,
	// while keeping `Store_Message.text` clean with the user's raw prompt!
	cli_in := len(cli_prompt_override) > 0 ? cli_prompt_override : prompt
	if !from_note {
		cli_in = mention_files_for_provider(cli_in, spec.provider) // mention_tokens.odin
		if len(th.host) == 0 && plugin_skills_in_text(spec) do cli_in = plugin_skills_expand(cli_in)
	}
	// Snapshot previous provider's native context telemetry before switching away so round-trip
	// switches (e.g. Claude -> Gemini -> Claude) subtract accurate prior native occupancy.
	if prev_p, has_prev := th.last_provider.?; has_prev && prev_p != spec.provider {
		thread_record_provider_ctx(th, prev_p, th.ctx_used_tokens, th.ctx_window_tokens)
	}
	if !defer_sync do agent_defaults_reload()
	auto_compact := agent_defaults_auto_compact(spec.provider)
	acp_fresh := acp_launch_prepare(th, spec, cli_in, attachments) // acp_driver.odin
	bg_swapped, bg_pre_tokens, bg_post_tokens := bg_compact_consume_for_turn(d, th, spec, prompt) // bg_compaction.odin
	undo_at, undo_drop: string
	if spec.provider == .Claude && len(th.claude_drop_turn) > 0 { // after Undo Send (thread_branch.odin)
		known: bool
		if len(th.host) == 0 do undo_at, undo_drop, known = claude_undo_point(th)
		if !known || (len(undo_at) > 0 && !claude_can_rewind()) {
			undo_at, undo_drop = "", ""
			claude_resume_forget(th)
		} else if len(undo_at) == 0 {
			claude_resume_clear(th)
		}
	}
	cli_sid, _ := thread_resume_sid(th, spec.provider)
	if spec.provider == .Claude do fork_parent_moves_on(d, th.claude_sid) // thread_branch.odin
	if spec.provider == .Codex do codex_fork_parent_moves_on(d, th.codex_sid) // thread_branch.odin
	if spec.provider == .Gemini do fork_parent_moves_on(d, th.gemini_sid) // thread_branch.odin
	prior_lim := (prompt_at >= 0 && prompt_at < len(th.messages) && th.messages[prompt_at].from_user && len(cli_sid) == 0) ? prompt_at : -1
	handoff := handoff_build(th, spec.provider, cli_in, context.temp_allocator, attachments, prior_lim, spec.id, auto_compact)
	effective_prompt := handoff.prompt
	native_atts := handoff.native_atts // current attachments + carried recent images/PDFs on provider switch
	readable := handoff_attachments(th, native_atts, effective_prompt, acp_fresh) // also the earlier files a handoff names

	th.running = true
	now := diri_now_unix()
	msg_idx := daemon_append_turn(d, th, spec, prompt, req_cwd, attachments, user_mention, true, prompt_at, from_note)
	if bg_swapped {
		compaction_end(d, th, msg_idx, bg_pre_tokens, bg_post_tokens, false)
	}
	turn_key := turn_prompt_key(th, msg_idx)
	cwd := daemon_thread_cwd(d, th, req_cwd)

	// Fast path: if a standby pre-warmed local process matches this turn (Claude stream-json,
	// Gemini `agy acp`, or Codex `codex app-server`), adopt it and advance BEFORE state.json disk
	// write / broadcast so the request is already in flight while persistence and checkpoints run.
	launch_spec := claude_modes_spec(model_resolve_for_launch(spec), th) // claude_modes.odin
	extra_key := agent_defaults_effective_extra_key(launch_spec.provider, th.extra_args)
	auto_compact = agent_defaults_auto_compact(launch_spec.provider)
	sid, fork := thread_resume_sid(th, launch_spec.provider)
	if launch_spec.provider == .Claude do claude_session_begin(th) // claude_cli.odin
	perm := perm_mode_resolved(perm_mode_for_thread(&d.state, th))
	if !from_note && len(th.host) == 0 && prewarm_provider_supported(launch_spec.provider) {
		pw_eligible := false
		pw_extra := extra_key
		pw_suggest := false
		#partial switch launch_spec.provider {
		case .Claude:
			pw_eligible = len(sid) == 0 && len(readable) == 0 && !th.code_mode
			pw_extra = claude_launch_key(extra_key, th.claude_style, th.claude_sandbox)
		case .Gemini:
			// `agy acp` passes attachment folders as `--add-dir` on argv; a turn with attachments
			// must not adopt a zero-attachment prewarmed process.
			pw_eligible = len(readable) == 0
			pw_suggest = prompt_suggestion_enabled(d, th, .Gemini)
		case .Codex:
			// `codex app-server` receives attachments and thread/resume over JSON-RPC after
			// initialize, so both fresh and resumed local Codex turns can adopt a warm server.
			pw_eligible = true
		}
		if pw_eligible {
			pw_acct_want := prewarm_account(launch_spec.provider, daemon_thread_space(d, th))
			if pw_pid, pw_in, pw_out, pw_err, pw_acct, pw_buf, pw_lock, pw_ok := prewarm_take(
				d, launch_spec.provider, th.id, launch_spec, perm, cwd, pw_extra,
				pw_acct_want, th.parent_id, auto_compact, pw_suggest,
			); pw_ok {
				append(&d.jobs, Daemon_Job{
					thread_id    = strings.clone(th.id),
					msg_idx      = msg_idx,
					provider     = launch_spec.provider,
					model_id     = strings.clone(launch_spec.id),
					extra_args   = strings.clone(extra_key),
					pid          = pw_pid,
					stdout_fd    = pw_out,
					stderr_fd    = pw_err,
					out_buf      = pw_buf,
					started_at   = now,
					stdin_fd     = pw_in,
					refresh_lock = pw_lock,
				})
				job := &d.jobs[len(d.jobs) - 1]
				live_begin(job, turn_key, launch_spec)
				job.live.auto_compact = auto_compact
				limit_job_set_account(&job.limit, pw_acct, launch_spec.provider)
				cua_turn_begin(job, launch_spec.effort)
				turn_resume_on_start(d, th, msg_idx, launch_spec, cwd, now)

				#partial switch launch_spec.provider {
				case .Claude:
					job.live.modes = {} // it started without knowing them
					daemon_read_job_lines(d, job, 0) // what it said while it waited, or the next line is lost with it
					// `initialize` was already sent during prewarm; send the user message immediately!
					live_claude_modes(job, launch_spec.modes)
					_ = ask_job_send_prompt(job, effective_prompt, turn_key, native_atts, cwd)
				case .Gemini:
					// `initialize` (id=1) was already sent during prewarm; attach ACP state, configure
					// model/mode, then drain early stdout lines so `initialize` response immediately
					// advances into `session/new` / `session/resume` / `session/load` / `session/fork`.
					acp_job_begin(d, job, effective_prompt, acp_fresh, cwd, launch_spec.effort, native_atts, readable, init_sent = true)
					gemini_acp_job_setup(job, launch_spec, perm_mode_for_thread(&d.state, th))
					daemon_read_job_lines(d, job, 0)
					daemon_drain_job_pipes(d, job)
				case .Codex:
					// `initialize` (id=1) was already sent during prewarm; attach Codex state and drain
					// early stdout lines so `initialize` response immediately sends `initialized` +
					// `thread/start` or `thread/resume`.
					codex_server_job_begin(d, job, launch_spec, effective_prompt, acp_fresh, cwd, native_atts, perm_mode_for_thread(&d.state, th), init_sent = true)
					daemon_read_job_lines(d, job, 0)
					daemon_drain_job_pipes(d, job)
				}

				if !defer_sync {
					daemon_save_soon(d) // daemon_fleet.odin
					daemon_state_soon(d)
				}
				if len(th.parent_id) == 0 && title_due(th, is_new_thread) {
					daemon_spawn_title_job(d, th.id, prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(prompt)))))
				}
				checkpoint_turn_begin(th.id, cwd, checkpoint_thread_turn_count(th))
				return
			}
		}
		if d.prewarm.active && d.prewarm.tid == th.id do prewarm_clear(d)
	}

	// Persist and notify all connected GUI/TUI clients, once for all turns started in this loop turn
	if !defer_sync {
		daemon_save_soon(d) // daemon_fleet.odin
		daemon_state_soon(d)
	}

	// Spawn async background LLM title rename for root threads only.
	// Child threads already carry a clear `@Handle · <preview>` title; skipping Haiku title spawns
	// avoids extra CLI boots and prevents mutating `th.title` (and CUA MCP config) between turns.
	if len(th.parent_id) == 0 && title_due(th, is_new_thread) {
		daemon_spawn_title_job(d, th.id, prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(prompt)))))
	}

	if len(th.host) > 0 {
		daemon_launch_remote_turn(d, th, spec, effective_prompt, msg_idx, now, native_atts)
		return
	}

	// Snapshot the work tree before the agent touches it (background, never blocks this loop).
	checkpoint_turn_begin(th.id, cwd, checkpoint_thread_turn_count(th))

	inj, extra := daemon_turn_tool_args(d, th, spec)

	// Spawn real local subscription CLI via direct argv (ZERO shell concatenation!)

	user_extra := make([dynamic]string, 0, 8, context.temp_allocator)
	agent_extra_args_append(&user_extra, launch_spec.provider, th.extra_args, context.temp_allocator)
	for ua in user_extra do append(&extra, ua)

	// Claude reads the prompt from stdin so it can also receive AskUserQuestion answers (ask_user.odin).
	stdin_prompt := launch_spec.provider == .Claude || launch_spec.provider == .Acp || launch_spec.provider == .Gemini || launch_spec.provider == .Grok || launch_spec.provider == .Codex // Gemini/Grok: ACP; Codex: app-server; Pi: RPC
	is_pi_rpc := launch_spec.provider == .Acp && pi_is_model(launch_spec.id)
	if is_pi_rpc do plugin_skill_args(&user_extra, .Pi)
	pi_resumed := false
	cl: Claude_Launch
	if launch_spec.provider == .Claude {
		cl = claude_launch_for(th.claude_style, th.claude_sandbox, len(sid) > 0, cwd)
		cl.resume_at, cl.drop_turn = undo_at, undo_drop
	}
	cl.auto_compact = auto_compact
	argv := build_provider_argv(launch_spec, sid, effective_prompt, context.temp_allocator, readable, extra[:], stdin_prompt, perm, th.code_mode, cl, fork)
	if is_pi_rpc do argv, pi_resumed = pi_build_argv(launch_spec, th.acp_sid, th.acp_agent, user_extra[:], context.temp_allocator)
	if launch_spec.provider == .Gemini do argv = gemini_acp_argv(readable, perm_mode_for_thread(&d.state, th), user_extra[:])
	if launch_spec.provider == .Grok do argv = grok_acp_argv(perm_mode_for_thread(&d.state, th), user_extra[:])
	if launch_spec.provider == .Codex do argv = codex_server_argv(extra[:], perm_mode_for_thread(&d.state, th))
	ask_apply_bin_override(launch_spec.provider, argv)
	acct := accounts_apply_argv(&g_accounts, launch_spec.provider, &argv, daemon_thread_space(d, th)) // accounts.odin
	if launch_spec.provider == .Codex do mcpx_argv_env(&argv, inj.env_vars[:]) // mcpx_inject.odin: the token for shared MCP servers
	if launch_spec.provider == .Gemini do agy_turn_prepare(&argv, inj.env_vars[:]) // agy_mcp.odin
	custom_bin := false
	if len(g_ask_agent_bin_override[launch_spec.provider]) == 0 {
		custom_bin = agent_defaults_apply_argv(launch_spec.provider, &argv, context.temp_allocator)
		if !custom_bin {
			switch launch_spec.provider {
			case .Claude: _ = cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
			case .Codex:  _ = cli_resolve_local_argv(&argv, "codex", context.temp_allocator)
			case .Gemini: _ = cli_resolve_local_argv(&argv, "agy", context.temp_allocator)
			case .Grok:   // already resolved with PATH via grok_acp_argv
			case .Acp:    // already resolved with PATH via acp_append_argv
			}
		}
	}
	if launch_spec.provider == .Claude do claude_mcp_wait_argv(&argv, launch_spec.id, claude_config_dir(), cwd) // claude_startup.odin
	rlock: Claude_Refresh_Lock
	if launch_spec.provider == .Claude {
		l, cfg_dir, is_def, acc_key, wait := claude_refresh_gate_try_start(d, argv[:])
		if wait {
			claude_refresh_gate_enqueue_turn(
				d, acc_key, cfg_dir, is_def, th.id, msg_idx, launch_spec,
				extra_key, acct, turn_key, effective_prompt, cwd, attachments,
				auto_compact, now, stdin_prompt, argv[:], require_cwd = from_note || th.cwd_fixed,
			)
			return
		}
		rlock = l
	}
	ccwd := len(cwd) > 0 ? strings.clone_to_cstring(cwd, context.temp_allocator) : cstring("")

	pid: i32 = -1
	out_fd: i32 = -1
	err_fd: i32 = -1
	in_fd: i32 = -1
	spawn_rc := daemon_spawn_turn_child(raw_data(argv), ccwd, &pid, stdin_prompt ? &in_fd : nil, &out_fd, &err_fd, from_note || th.cwd_fixed)
	if spawn_rc != 0 {
		claude_refresh_lock_release(&rlock)
		th.running = false
		th.last_error = strings.clone(len(cwd) > 0 && !os.exists(cwd) ? fmt.tprintf("This session's folder no longer exists: %s", cwd) : fmt.tprintf("Failed to launch %s CLI", launch_spec.label)) // a worktree cleaned up (worktree_cleanup.odin)
		_ = group_settle_child_turn(&d.state, th.id, "", 0, th.last_error) // group_chat.odin
		th = &d.state.threads[store_find_thread(&d.state, th.id)]
		if len(th.parent_id) > 0 do group_relay_check(&d.state, th.parent_id)
		daemon_save_state(d)
		daemon_broadcast_done(d, th, msg_idx)
		daemon_broadcast_state(d)
		return
	}

	append(&d.jobs, Daemon_Job{
		thread_id    = strings.clone(th.id),
		msg_idx      = msg_idx,
		provider     = launch_spec.provider,
		model_id     = strings.clone(launch_spec.id),
		extra_args   = strings.clone(extra_key),
		pid          = pid,
		stdout_fd    = out_fd,
		stderr_fd    = err_fd,
		started_at   = now,
		stdin_fd     = in_fd,
		refresh_lock = rlock,
	})
	live_begin(&d.jobs[len(d.jobs) - 1], turn_key, launch_spec) // live_turns.odin
	d.jobs[len(d.jobs) - 1].live.auto_compact = auto_compact
	limit_job_set_account(&d.jobs[len(d.jobs) - 1].limit, acct, launch_spec.provider)
	cua_turn_begin(&d.jobs[len(d.jobs) - 1], launch_spec.effort) // cua_trace.odin
	turn_resume_on_start(d, th, msg_idx, launch_spec, cwd, now)
	if is_pi_rpc {
		pi_job_begin(d, &d.jobs[len(d.jobs) - 1], launch_spec, effective_prompt, acp_fresh, cwd, native_atts, pi_resumed)
	} else if launch_spec.provider == .Acp || launch_spec.provider == .Gemini || launch_spec.provider == .Grok {
		acp_job_begin(d, &d.jobs[len(d.jobs) - 1], effective_prompt, acp_fresh, cwd, launch_spec.effort, native_atts, readable)
		if launch_spec.provider == .Gemini do gemini_acp_job_setup(&d.jobs[len(d.jobs) - 1], launch_spec, perm_mode_for_thread(&d.state, th)) // gemini_acp.odin
		if launch_spec.provider == .Grok do grok_acp_job_setup(&d.jobs[len(d.jobs) - 1], launch_spec, perm_mode_for_thread(&d.state, th)) // grok_build.odin
	} else if launch_spec.provider == .Codex {
		codex_server_job_begin(d, &d.jobs[len(d.jobs) - 1], launch_spec, effective_prompt, acp_fresh, cwd, native_atts, perm_mode_for_thread(&d.state, th))
	} else if stdin_prompt {
		job := &d.jobs[len(d.jobs) - 1]
		_ = ask_job_send_prompt(job, effective_prompt, turn_key, native_atts, cwd)
		if launch_spec.provider == .Claude do _ = live_claude_ask_commands(job)
	}
}

// The same CLI turn on th.host (remote_chat.odin): injects remote `diri-computer-use` MCP
// (put on the host in the background on first use) so remote Claude/Codex chats drive the host seamlessly.
daemon_launch_remote_turn :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, prompt: string, msg_idx: int, now: i64, attachments: []string = nil) {
	if spec.provider == .Acp { // acp_driver.odin runs local agents only
		th.running = false
		th.last_error = fmt.aprintf("%s runs on this Mac only", spec.label)
		daemon_save_state(d)
		daemon_broadcast_done(d, th, msg_idx)
		daemon_broadcast_state(d)
		return
	}
	launch_spec := claude_modes_spec(model_resolve_for_launch(spec), th) // claude_modes.odin
	launch_spec.speed = speed_wire_for_model(launch_spec.id, th) // codex_modes.odin
	agent_defaults_reload()
	sid := thread_provider_sid(th, launch_spec.provider)
	// Claude takes the prompt on stdin so AskUserQuestion can be answered (ask_user.odin).
	// Remote Codex turns with image attachments run `codex app-server` over piped stdin so
	// pasted Mac screenshots are inlined as `data:<mime>;base64,...` image URLs (codex_server.odin).
	remote_codex_appserver := launch_spec.provider == .Codex && len(prompt_image_paths_nl(attachments, context.temp_allocator)) > 0
	stdin_prompt := launch_spec.provider == .Claude || remote_codex_appserver
	remote_extra_cua := remote_chat_cua_extra_args(th.host, launch_spec.provider, th.title, model_is_fast_executor(launch_spec.id, launch_spec.effort), context.temp_allocator)
	remote_extra := make([dynamic]string, 0, len(remote_extra_cua) + 8, context.temp_allocator)
	for ea in remote_extra_cua do append(&remote_extra, ea)
	agent_extra_args_append(&remote_extra, launch_spec.provider, th.extra_args, context.temp_allocator)
	extra_key := agent_defaults_effective_extra_key(launch_spec.provider, th.extra_args)
	auto_compact := agent_defaults_auto_compact(launch_spec.provider)
	cl: Claude_Launch
	if launch_spec.provider == .Claude do cl = claude_launch_for(th.claude_style, .Off, len(sid) > 0, "", remote = true)
	cl.auto_compact = auto_compact
	perm_eff := perm_mode_for_thread(&d.state, th)
	argv: []string
	if remote_codex_appserver {
		argv = remote_chat_argv(codex_server_argv(remote_extra[:], perm_eff)[:])
	} else {
		argv = remote_chat_argv(build_provider_argv(launch_spec, sid, prompt, context.temp_allocator, nil, remote_extra[:], stdin_prompt, perm_mode_resolved(perm_eff), th.code_mode, cl)[:])
	}
	rsid := remote_new_sid()
	fd, ok := remote_chat_start(th.host, rsid, provider_name(launch_spec.provider), th.title, argv, th.remote_cwd, th.origin, stdin_prompt, launch_spec.provider, daemon_thread_space(d, th))
	if !ok {
		delete(rsid)
		th.running = false
		th.last_error = fmt.aprintf("Could not reach %s", th.host)
		daemon_save_state(d)
		daemon_broadcast_done(d, th, msg_idx)
		daemon_broadcast_state(d)
		return
	}
	append(&d.jobs, Daemon_Job{
		thread_id   = strings.clone(th.id),
		msg_idx     = msg_idx,
		provider    = launch_spec.provider,
		model_id    = strings.clone(launch_spec.id),
		extra_args  = strings.clone(extra_key),
		pid         = -1,
		stdout_fd   = i32(fd),
		stderr_fd   = -1,
		started_at  = now,
		remote_host = strings.clone(th.host),
		remote_sid  = rsid,
		stdin_fd    = stdin_prompt ? i32(remote_chat_dup(fd)) : -1,
	})
	turn_key := turn_prompt_key(th, msg_idx)
	live_begin(&d.jobs[len(d.jobs) - 1], turn_key, launch_spec) // live_turns.odin
	d.jobs[len(d.jobs) - 1].live.auto_compact = auto_compact
	d.jobs[len(d.jobs) - 1].live.host_acct = strings.clone(live_host_account(d, th, launch_spec.provider))
	turn_resume_on_start(d, th, msg_idx, launch_spec, th.remote_cwd, now)
	if remote_codex_appserver {
		codex_server_job_begin(d, &d.jobs[len(d.jobs) - 1], launch_spec, prompt, "", th.remote_cwd, attachments, perm_eff)
	} else if stdin_prompt {
		_ = ask_job_send_prompt(&d.jobs[len(d.jobs) - 1], prompt, turn_key, attachments)
	}
}

daemon_extract_attachments :: proc(obj: json.Object, allocator := context.temp_allocator) -> []string {
	atts := make([dynamic]string, 0, 4, allocator)
	if av, ok := obj["attachments"]; ok {
		if aarr, is_a := av.(json.Array); is_a {
			for item in aarr {
				if s, is_s := item.(json.String); is_s {
					tr := strings.trim_space(s)
					if len(tr) > 0 do append(&atts, tr)
				}
			}
		}
	}
	return atts[:]
}

daemon_handle_send :: proc(d: ^Daemon, obj: json.Object, client_fd: i32 = -1) {
	prompt := strings.trim_space(text_lf(json_obj_str(obj, "prompt", ""))) // "\r\n" from MCP or remote senders (bubble_text.odin)
	atts := daemon_extract_attachments(obj, context.temp_allocator)
	if len(prompt) == 0 && len(atts) == 0 do return
	if len(prompt) == 0 && len(atts) > 0 {
		prompt = "Review the attached files."
	}

	req_tid := json_obj_str(obj, "thread_id", "")
	group_idx := json_obj_int(obj, "group_idx", 0)
	model_id := json_obj_str(obj, "model_id", "")
	if len(model_id) == 0 {
		model_id = len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id()
	}
	spec := model_spec_by_id(model_id)
	if e, ok_e := effort_parse(json_obj_str(obj, "effort", "")); ok_e do spec.effort = effort_clamp(spec, e)
	req_extra, has_req_extra, _ := agent_extra_args_from_json(obj, "extra_args", context.temp_allocator)
	req_cwd := json_obj_str(obj, "cwd", "")
	new_local_only := json_obj_bool(obj, "new_local_only", false)
	if new_local_only {
		// The roster may have moved. Resolve only the exact path that was
		// approved, never a new occupant of the old group slot.
		if group_idx < 0 || group_idx >= len(d.state.groups) || d.state.groups[group_idx].path != req_cwd {
			group_idx = -1
			for &g, gi in d.state.groups do if g.path == req_cwd {
				group_idx = gi
				break
			}
		}
		jid := json_obj_str(obj, "msg_id", "")
		if !thread_id_is_client_proposed(req_tid) || !journal_jid_ok(jid) do return
		ti := store_find_thread(&d.state, req_tid)
		// A duplicate delivery must never queue the prompt or erase the thread.
		if ti >= 0 && journal_find_msg(&d.state.threads[ti], jid) >= 0 do return
		if ti >= 0 || group_idx < 0 || !path_abs(req_cwd) || !os.is_dir(req_cwd) || len(json_obj_str(obj, "host", "")) > 0 {
			daemon_send_line(client_fd, fmt.tprintf("{{\"ev\":\"note_refused\",\"thread_id\":\"%s\",\"msg_id\":\"%s\"}}", req_tid, jid))
			return
		}
	}
	req_mode := send_mode_parse(strings.to_lower(strings.trim_space(json_obj_str(obj, "mode", "auto")), context.temp_allocator))
	by := json_obj_str(obj, "sender_session_id", "") // an agent's diri_send_message
	steer := send_wants_steer(req_mode)
	from_tool := json_obj_bool(obj, "tool", false) // diri_send_message: it is told what happened (agent_send.odin)
	if from_tool {
		if "effort" not_in obj do spec.effort = agent_send_effort(d, req_tid, spec)
		if why := agent_send_refusal(d, req_tid, by, spec, req_cwd, has_req_extra ? req_extra : "", has_req_extra, req_mode == .Steer); len(why) > 0 {
			agent_send_refused(client_fd, why)
			return
		}
	}
	// No level came with it (an older app, the terminal client): the chat's own.
	if !from_tool && len(json_obj_str(obj, "effort", "")) == 0 {
		if ti := store_find_thread(&d.state, req_tid); ti >= 0 do spec.effort = chat_effort(&d.state.threads[ti], spec)
	}
	journal_daemon_take_send(d, obj) // the app's journal id for this prompt (thread_journal.odin)

	// Ensure thread exists (or create new at front so it appears at top of sidebar!)
	tidx := len(req_tid) > 0 ? store_find_thread(&d.state, req_tid) : -1
	created := tidx < 0
	is_new_thread := created
	if created {
		d.next_seq += 1
		// The GUI shows a new session before it exists here; adopt its id so both sides agree (send_instant.odin).
		new_id := thread_id_is_client_proposed(req_tid) ? strings.clone(req_tid) : fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq)
		prov_title := clean_provisional_title(prompt, context.allocator)
		th := Store_Thread{
			id         = new_id,
			group_idx  = group_idx,
			title      = prov_title,
			cwd        = strings.clone(req_cwd),
			model_id   = strings.clone(spec.id),
			extra_args = has_req_extra ? strings.clone(req_extra) : "",
			updated_at = diri_now_unix(),
		}
		remote_chat_thread_target(&th, obj, nil)
		chat_effort_daemon_new_thread(&th, obj) // chat_effort.odin
		approvals_daemon_new_thread(&th, obj) // approvals.odin
		code_mode_daemon_new_thread(&th, obj) // code_mode.odin
		claude_modes_daemon_new_thread(&th, obj) // claude_modes.odin
		codex_modes_daemon_new_thread(&th, obj) // codex_modes.odin
		inject_at(&d.state.threads, 0, th)
		tidx = 0
	} else {
		th := &d.state.threads[tidx]
		if has_req_extra && th.extra_args != req_extra {
			delete(th.extra_args)
			th.extra_args = strings.clone(req_extra)
		}
		// Opened empty (from a phone): still called after its model, so the first message names it.
		if len(th.messages) == 0 && len(prompt) > 0 && !th.named && th.title == model_spec_by_id(th.model_id).short {
			is_new_thread = true
			delete(th.title)
			th.title = clean_provisional_title(prompt, context.allocator)
		}
	}

	// A session writing to the agent that opened it: that agent gets it like a reply, after its
	// turn, and the person's chat and follow-up queue don't show it as if they had typed it.
	// A steer into a running turn goes the way every steer does.
	cuts_in := from_tool && req_mode == .Steer && agent_send_busy(d, &d.state.threads[tidx])
	if !cuts_in && !is_new_thread && len(by) > 0 && len(atts) == 0 && !json_obj_bool(obj, "ask_answer", false) && daemon_child_of(d, by, d.state.threads[tidx].id) {
		to := strings.clone(d.state.threads[tidx].id, context.temp_allocator)
		from_model := fam_sender_model(by)
		if ci := store_find_thread(&d.state, by); ci >= 0 do from_model = d.state.threads[ci].model_id
		waits := group_relay_waits(d, tidx)
		group_relay_post(d, to, by, strings.clone(from_model, context.temp_allocator), prompt, .Message, agent_only = true)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		if from_tool do agent_send_result(client_fd, waits ? .Queue : .Start, false)
		return
	}
	// "Approve and implement" on a Codex plan card (agent_events_ui.odin, phone_chat.odin).
	if plan := json_obj_str(obj, "approved_plan", ""); len(plan) > 0 && !is_new_thread {
		codex_server_approve_plan(d, &d.state.threads[tidx], spec, plan)
	}
	busy := agent_send_busy(d, &d.state.threads[tidx])
	can_undo := !from_tool && !new_local_only && len(by) == 0 && undo_send_open(d, &d.state.threads[tidx])
	sent_at := time.tick_now()
	choice := daemon_submit(d, tidx, spec, prompt, req_cwd, atts, steer, is_new_thread, by, before = json_obj_str(obj, "queue_before", ""), no_queue = from_tool && req_mode == .Steer, from_note = new_local_only)
	if can_undo && choice != .Queue {
		undo_send_started(&d.state.threads[tidx], json_obj_str(obj, "msg_id", ""), created, sent_at)
	}
	if !from_tool do return
	if choice == .Queue && req_mode == .Steer do agent_send_refused(client_fd, AGENT_STEER_LATE)
	else do agent_send_result(client_fd, choice, busy)
}

// `child` (a chat or a terminal) was opened by `parent`.
daemon_child_of :: proc(d: ^Daemon, child, parent: string) -> bool {
	if len(child) == 0 || child == parent do return false
	if ci := store_find_thread(&d.state, child); ci >= 0 do return d.state.threads[ci].parent_id == parent
	if r, ok := fam_row(child); ok do return r.parent == parent
	return false
}

daemon_handle_client_line :: proc(d: ^Daemon, client_fd: i32, line: string) {
	trimmed := strings.trim_space(line)
	if len(trimmed) < 2 do return

	val, err := json.parse(transmute([]u8)trimmed)
	if err != .None do return
	defer json.destroy_value(val)

	obj, is_obj := val.(json.Object)
	if !is_obj do return

	op := json_obj_str(obj, "op", "")
	switch op {
	case "get_state":
		if _, part := obj["last"]; part { // state_part.odin
			daemon_state_part_get(d, client_fd, trimmed, obj)
			return
		}
		ci := daemon_client_index(d, client_fd)
		tail := json_obj_bool(obj, "tail", false)
		if ci >= 0 do d.clients[ci].tail = tail
		daemon_send_line(client_fd, daemon_build_state_event(d, tail = tail ? &State_Tail{} : nil))

	case "thread_history": // state_tail.odin
		daemon_send_line(client_fd, daemon_history_line(d, json_obj_str(obj, "thread_id", ""), json_obj_int(obj, "to", 0)))

	case "send":
		daemon_handle_send(d, obj, client_fd)

	case "prewarm": // daemon_prewarm.odin
		daemon_handle_prewarm(d, obj)

	case "prewarm_cancel": // daemon_prewarm.odin
		prewarm_clear(d)

	case "undo_send":
		daemon_handle_undo_send(d, client_fd, obj)

	case "branch_thread": // edit / retry / fork / revert (thread_branch.odin)
		daemon_handle_branch_thread(d, obj)

	case "side_ask": // a question on the side (side_chat_daemon.odin)
		side_daemon_ask(d, obj)

	case "dismiss_error":
		daemon_handle_dismiss_error(d, obj) // chat_error_card.odin

	case "turn_resume_now", "turn_resume_dismiss", "turn_resume_mark_update":
		_ = turn_resume_daemon_handle_op(d, op, obj) // turn_resume.odin

	case "stop":
		tid := json_obj_str(obj, "thread_id", "")
		daemon_stop_thread(d, tid)

	case "thread_move": // machine_move.odin
		move_daemon_thread(d, obj)

	case "flush": // machine_backup.odin: commit state.json before archiving
		daemon_save_state(d, now = true)
		daemon_send_line(client_fd, `{"ev":"flush","ok":true}`)

	case "ask_answer", "ask_dismiss": // ask_user.odin
		_ = ask_daemon_handle_op(d, op, obj)

	case "approval_decide", "set_perm_mode", "set_project_perm_mode", "approval_rule_remove", "set_default_perm_mode": // approvals.odin
		_ = approvals_daemon_handle_op(d, op, obj)
		if op == "set_perm_mode" || op == "set_project_perm_mode" || op == "set_default_perm_mode" {
			if d.prewarm.active do prewarm_clear(d)
		}

	case "set_code_mode": // code_mode.odin
		code_mode_daemon_handle_op(d, obj)

	case "set_thread_effort": // chat_effort.odin
		chat_effort_daemon_handle_op(d, obj)

	case "set_claude_mode": // claude_modes.odin
		claude_modes_daemon_handle_op(d, obj)
		if d.prewarm.active do prewarm_clear(d)
	case "set_codex_persistent": // codex_modes.odin
		codex_modes_daemon_handle_op(d, obj)
	case "set_thread_speed":
		chat_speed_daemon_handle_op(d, obj)

	case "steer_queued": // followup_queue.odin
		if tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", "")); tidx >= 0 {
			daemon_queue_steer(d, tidx, strings.trim_space(json_obj_str(obj, "queue_id", "")))
		}

	case "remove_queued":
		tid := json_obj_str(obj, "thread_id", "")
		qid := strings.trim_space(json_obj_str(obj, "queue_id", ""))
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 && len(qid) > 0 {
			th := &d.state.threads[tidx]
			for &q, i in th.queued {
				if q.id == qid {
					_ = daemon_remove_queued_at(d, tidx, i)
					break
				}
			}
		}

	case "edit_queued":
		qid := strings.trim_space(json_obj_str(obj, "queue_id", ""))
		if tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", "")); tidx >= 0 && len(qid) > 0 {
			atts := make([dynamic]string, 0, 4, context.temp_allocator)
			if arr, is_arr := obj["attachments"].(json.Array); is_arr {
				for v in arr do if s := json_val_str(v); len(s) > 0 do append(&atts, s)
			}
			_ = daemon_edit_queued(d, tidx, qid, json_obj_str(obj, "prompt", ""), atts[:]) // followup_queue.odin
		}

	case "reorder_queued":
		tid := json_obj_str(obj, "thread_id", "")
		qid := strings.trim_space(json_obj_str(obj, "queue_id", ""))
		delta := json_obj_int(obj, "delta", 0)
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 && len(qid) > 0 && (delta == -1 || delta == 1) {
			_ = daemon_reorder_queued(d, tidx, qid, delta)
		}

	case "clear_queued":
		tid := json_obj_str(obj, "thread_id", "")
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 {
			th := &d.state.threads[tidx]
			if len(th.queued) > 0 {
				for &q in th.queued {
					journal_daemon_unqueued(d, th.id, &q) // thread_journal.odin
					queued_message_destroy(&q)
				}
				clear(&th.queued)
				th.updated_at = diri_now_unix()
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "set_thread_model":
		tid := json_obj_str(obj, "thread_id", "")
		mid := json_obj_str(obj, "model_id", "")
		if len(mid) > 0 {
			spec := model_spec_by_id(mid)
			delete(d.state.prefs.default_model)
			d.state.prefs.default_model = strings.clone(spec.id)
			if ti := store_find_thread(&d.state, tid); ti >= 0 {
				delete(d.state.threads[ti].model_id)
				d.state.threads[ti].model_id = strings.clone(spec.id)
				chat_effort_pin(&d.state.threads[ti], spec) // chat_effort.odin
			}
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "save_prefs":
		if pv, ok := obj["prefs"]; ok {
			if pobj, is_o := pv.(json.Object); is_o {
				store_prefs_from_json(pobj, &d.state.prefs)
				if d.prewarm.active do prewarm_clear(d)
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "import_onboarding":
		if pv, ok := obj["prefs"]; ok {
			if pobj, is_o := pv.(json.Object); is_o {
				store_prefs_from_json(pobj, &d.state.prefs)
			}
		}
		d.state.prefs.onboarding_completed = true

		if gv, ok := obj["groups"]; ok {
			if garr, is_a := gv.(json.Array); is_a && len(garr) > 0 {
				// Merge by path: existing groups keep their index, so every thread's group_idx
				// still points at its own project. Replacing the list re-homed threads.
				for item in garr {
					if gobj, is_o := item.(json.Object); is_o {
						gname := json_obj_str(gobj, "name", "")
						gpath := json_obj_str(gobj, "path", "")
						key := strings.trim_right(gpath, "/")
						exists := false
						for &eg in d.state.groups {
							if (len(key) > 0 && strings.trim_right(eg.path, "/") == key) || (len(key) == 0 && eg.name == gname) {
								exists = true
								break
							}
						}
						if exists do continue
						append(&d.state.groups, Store_Group{
							name = strings.clone(gname),
							path = strings.clone(gpath),
						})
					}
				}
			}
		}
		if tv, ok := obj["threads"]; ok {
			if tarr, is_a := tv.(json.Array); is_a && len(tarr) > 0 {
				// Keep any existing user threads with messages; replace empty/imported stubs cleanly
				for item in tarr {
					if tobj, is_o := item.(json.Object); is_o {
						title := json_obj_str(tobj, "title", "")
						if len(title) == 0 do continue
						gidx := json_obj_int(tobj, "group_idx", 0)
						// Deduplicate by group + title
						exists := false
						for &et in d.state.threads {
							if et.group_idx == gidx && et.title == title {
								exists = true
								break
							}
						}
						if exists do continue
						d.next_seq += 1
						new_id := fmt.aprintf("imp-%d-%d", diri_now_unix(), d.next_seq)
						th := Store_Thread{
							id         = new_id,
							group_idx  = gidx,
							title      = strings.clone(title),
							model_id   = strings.clone(d.state.prefs.default_model),
							updated_at = diri_now_unix(),
						}
						append(&d.state.threads, th)
					}
				}
			}
		}
		daemon_save_state(d)
		daemon_broadcast_state(d)

	case "delete_thread":
		tid := json_obj_str(obj, "thread_id", "")
		// Never deletes, never stops a working agent: on disk, in history, ⌘⇧T (thread_journal.odin).
		if journal_daemon_close_thread(d, tid) {
			for rid in d.closed_redo do delete(rid)
			clear(&d.closed_redo)
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "journal_reopen": // history / search: a closed or lost conversation (thread_journal.odin)
		journal_daemon_reopen(d, json_obj_str(obj, "thread_id", ""))

	case "restore_closed":
		if journal_daemon_restore_closed(d) {
			// a session still working, or the newest closed one on disk (thread_journal.odin)
		} else if len(d.closed_undo) > 0 {
			entry := pop(&d.closed_undo)
			if entry.thread.group_idx >= 0 {
				if len(d.state.groups) > 0 {
					entry.thread.group_idx = clamp(entry.thread.group_idx, 0, len(d.state.groups) - 1)
				} else {
					entry.thread.group_idx = -1
				}
			}
			ins := clamp(entry.orig_idx, 0, len(d.state.threads))
			rid := strings.clone(entry.thread.id)
			inject_at(&d.state.threads, ins, entry.thread)
			limit_daemon_reopened(d, rid) // usage_limit.odin
			if len(d.closed_redo) >= 16 {
				delete(d.closed_redo[0])
				ordered_remove(&d.closed_redo, 0)
			}
			append(&d.closed_redo, rid)
			journal_daemon_closed(d, rid, false)
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "redo_close":
		if len(d.closed_redo) > 0 {
			rid := pop(&d.closed_redo)
			defer delete(rid)
			if journal_daemon_close_thread(d, rid) {
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "reorder_thread":
		src_id := json_obj_str(obj, "thread_id", "")
		dst_id := json_obj_str(obj, "target_thread_id", "")
		after := json_obj_bool(obj, "after", false)
		si := store_find_thread(&d.state, src_id)
		di := store_find_thread(&d.state, dst_id)
		// Reordering siblings must never bypass the project move checks.
		if si >= 0 && di >= 0 && si != di && d.state.threads[si].group_idx == d.state.threads[di].group_idx {
			moved := d.state.threads[si]
			ordered_remove(&d.state.threads, si)
			new_di := store_find_thread(&d.state, dst_id)
			if new_di >= 0 {
				ins := after ? (new_di + 1) : new_di
				ins = clamp(ins, 0, len(d.state.threads))
				inject_at(&d.state.threads, ins, moved)
			} else {
				append(&d.state.threads, moved)
			}
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "set_thread_group":
		daemon_move_chat_project(d, client_fd, obj)

	case "reorder_group":
		from_idx := json_obj_int(obj, "from_idx", -1)
		to_idx := json_obj_int(obj, "to_idx", -1)
		n_grp := len(d.state.groups)
		if from_idx >= 0 && from_idx < n_grp && to_idx >= 0 && to_idx < n_grp && from_idx != to_idx {
			moved_g := d.state.groups[from_idx]
			ordered_remove(&d.state.groups, from_idx)
			inject_at(&d.state.groups, to_idx, moved_g)
			// Remap every thread's group_idx cleanly so zero sessions jump projects!
			for &th in d.state.threads {
				if th.group_idx == from_idx {
					th.group_idx = to_idx
				} else if from_idx < to_idx && th.group_idx > from_idx && th.group_idx <= to_idx {
					th.group_idx -= 1
				} else if from_idx > to_idx && th.group_idx >= to_idx && th.group_idx < from_idx {
					th.group_idx += 1
				}
			}
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "add_group":
		name := strings.trim_space(json_obj_str(obj, "name"))
		path := strings.trim_space(json_obj_str(obj, "path"))
		if len(name) > 0 && len(d.state.groups) < MAX_GROUPS {
			exists := false
			for &g in d.state.groups {
				if (len(path) > 0 && g.path == path) || (len(path) == 0 && g.name == name) {
					exists = true
					break
				}
			}
			if !exists {
				append(&d.state.groups, Store_Group{
					name = strings.clone(name),
					path = strings.clone(path),
				})
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "set_thread_flags":
		tid := json_obj_str(obj, "thread_id", "")
		if ti := store_find_thread(&d.state, tid); ti >= 0 {
			th := &d.state.threads[ti]
			if _, has_p := obj["pinned"]; has_p {
				th.pinned = json_obj_bool(obj, "pinned", th.pinned)
			}
			if _, has_a := obj["archived"]; has_a {
				th.archived = json_obj_bool(obj, "archived", th.archived)
				if th.archived {
					th.pinned = false
					bg_compact_cancel(d, th.id) // bg_compaction.odin
				}
			}
			if _, has_n := obj["named"]; has_n do th.named = json_obj_bool(obj, "named", th.named) // session_rename.odin
			if nt := strings.trim_space(json_obj_str(obj, "title", "")); len(nt) > 0 && nt != th.title {
				delete(th.title)
				th.title = strings.clone(nt)
				journal_daemon_title(d, th.id, th.title)
			}
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "close_group_threads":
		gidx := json_obj_int(obj, "group_idx", -1)
		if gidx >= 0 && gidx < len(d.state.groups) {
			removed := false
			i := 0
			for i < len(d.state.threads) {
				if d.state.threads[i].group_idx == gidx && !d.state.threads[i].archived && !d.state.threads[i].closed_bg {
					if journal_daemon_close_at(d, i) do i += 1 // closed, not stopped (thread_journal.odin)
					removed = true
				} else {
					i += 1
				}
			}
			if removed {
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "delete_group":
		gidx := json_obj_int(obj, "group_idx", -1)
		if gidx >= 0 && gidx < len(d.state.groups) {
			i := 0
			for i < len(d.state.threads) {
				if d.state.threads[i].group_idx == gidx {
					if journal_daemon_close_at(d, i) { // still working: finishes without its project
						d.state.threads[i].group_idx = -1
						i += 1
					}
				} else {
					if d.state.threads[i].group_idx > gidx {
						d.state.threads[i].group_idx -= 1
					}
					i += 1
				}
			}
			delete(d.state.groups[gidx].name)
			delete(d.state.groups[gidx].path)
			ordered_remove(&d.state.groups, gidx)
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}

	case "open_browser_url": // term_browser.odin: terminal $BROWSER shim routing into Diri's browser pane
		term_browser_handle_daemon_op(d, client_fd, obj)

	case "open_tool_tab":
		kind := strings.to_lower(strings.trim_space(json_obj_str(obj, "kind", "")), context.temp_allocator)
		url := strings.trim_space(json_obj_str(obj, "url", ""))
		nid := strings.trim_space(json_obj_str(obj, "note_id", ""))
		title := strings.trim_space(json_obj_str(obj, "title", ""))
		split := strings.to_lower(strings.trim_space(json_obj_str(obj, "split", "right")), context.temp_allocator)
		tsid := strings.trim_space(json_obj_str(obj, "target_session_id", ""))
		if kind == "browser" || kind == "note" {
			daemon_broadcast_open_tool_tab(d, kind, url, nid, title, split, tsid, json_obj_bool(obj, "reuse", false), strings.trim_space(json_obj_str(obj, "tab", "")))
		}
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"kind\":")
		json_write_str(&rb, kind)
		strings.write_string(&rb, ",\"url\":")
		json_write_str(&rb, url)
		strings.write_string(&rb, ",\"note_id\":")
		json_write_str(&rb, nid)
		strings.write_string(&rb, ",\"split\":")
		json_write_str(&rb, split)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "resume_session":
		daemon_handle_resume_session(d, obj)

	case "t3_import":
		t3_daemon_op(d, obj) // t3_import.odin

	case "open_session":
		kind := json_obj_str(obj, "kind", "chat")
		parent_id := json_obj_str(obj, "parent_session_id", "")
		if len(parent_id) == 0 do parent_id = json_obj_str(obj, "parent_id", "")
		title := strings.trim_space(json_obj_str(obj, "title", ""))
		cwd := strings.trim_space(json_obj_str(obj, "cwd", ""))
		prompt := strings.trim_space(json_obj_str(obj, "prompt", ""))
		split := json_obj_str(obj, "split", "none")
		if kind == "browser" || kind == "note" {
			url := strings.trim_space(json_obj_str(obj, "url", ""))
			nid := strings.trim_space(json_obj_str(obj, "note_id", ""))
			daemon_broadcast_open_tool_tab(d, kind, url, nid, title, split, parent_id)
			rb: strings.Builder
			strings.builder_init(&rb, context.temp_allocator)
			strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"kind\":")
			json_write_str(&rb, kind)
			strings.write_string(&rb, ",\"url\":")
			json_write_str(&rb, url)
			strings.write_string(&rb, ",\"note_id\":")
			json_write_str(&rb, nid)
			strings.write_string(&rb, ",\"split\":")
			json_write_str(&rb, split)
			strings.write_byte(&rb, '}')
			daemon_send_line(client_fd, strings.to_string(rb))
			return
		}
		if fam_open_terminal_op(d, client_fd, obj) do return // term_family.odin
		mid := json_obj_str(obj, "model_id", "")
		gidx := session_op_project(d, obj, cwd) // session_project.odin
		if len(parent_id) > 0 {
			if pi := store_find_thread(&d.state, parent_id); pi >= 0 {
				gidx = d.state.threads[pi].group_idx
				if len(cwd) == 0 do cwd = d.state.threads[pi].cwd
			} else {
				fam_inherit(d, parent_id, &gidx, &cwd) // a terminal
			}
		}
		spec: Model_Spec
		if len(mid) > 0 {
			if resolved, ok_m := mention_resolve_model(mid); ok_m {
				spec = resolved
			} else {
				spec = model_spec_by_id(mid)
			}
		} else {
			spec = model_spec_by_id(len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id())
		}
		if e, ok_e := effort_parse(json_obj_str(obj, "effort", "")); ok_e do spec.effort = effort_clamp(spec, e)
		open_extra, _, _ := agent_extra_args_from_json(obj, "extra_args", context.temp_allocator)
		d.next_seq += 1
		new_id := fmt.aprintf("t-%d-%d", diri_now_unix(), d.next_seq)
		named := len(title) > 0 // a title it was given stays
		if !named {
			if len(prompt) > 0 {
				title = clean_provisional_title(prompt, context.temp_allocator)
			} else {
				title = spec.short
			}
		}
		caller := json_obj_str(obj, "caller_session_id", "")
		notify_on_completion := json_obj_bool(obj, "notify_on_completion", false) && len(caller) > 0
		th := Store_Thread{
			id                   = new_id,
			parent_id            = strings.clone(parent_id),
			task_by              = strings.clone(len(caller) > 0 && caller == parent_id ? caller : ""), // group_chat.odin
			notify_on_completion = notify_on_completion,
			notify_caller_id     = strings.clone(notify_on_completion ? caller : ""),
			kind                 = thread_kind_parse(kind),
			group_idx            = gidx,
			title                = strings.clone(title),
			named                = named,
			cwd                  = strings.clone(cwd),
			model_id             = strings.clone(spec.id),
			extra_args           = strings.clone(open_extra),
			updated_at           = diri_now_unix(),
		}
		{
			pi := len(parent_id) > 0 ? store_find_thread(&d.state, parent_id) : -1
			parent := pi >= 0 ? &d.state.threads[pi] : nil
			remote_chat_thread_target(&th, obj, parent)
			approvals_daemon_new_thread(&th, obj, parent) // approvals.odin
		}
		if schema, serr := result_schema_arg(obj); len(schema) > 0 || len(serr) > 0 { // session_result.odin
			if len(serr) == 0 && len(th.host) > 0 do serr = "result_schema isn't available for a session on a host yet."
			if len(serr) > 0 {
				store_thread_destroy(&th)
				rb := strings.builder_make(context.temp_allocator)
				strings.write_string(&rb, `{"ev":"mcp_result","ok":false,"error":`)
				json_write_str(&rb, serr)
				strings.write_byte(&rb, '}')
				daemon_send_line(client_fd, strings.to_string(rb))
				return
			}
			th.result_schema = strings.clone(schema)
		}
		chat_effort_pin(&th, spec) // chat_effort.odin
		inject_at(&d.state.threads, 0, th)
		created_id := strings.clone(d.state.threads[0].id, context.temp_allocator)
		if len(prompt) > 0 && kind == "chat" {
			asked := result_prompt(prompt, d.state.threads[0].result_schema)
			framed := len(caller) > 0 ? fam_frame_message(.Message, fam_session_title(d, caller), caller, asked) : (len(asked) > len(prompt) ? asked : "") // who it is from (group_chat.odin)
			daemon_launch_thread_turn(d, 0, spec, prompt, cwd, nil, true, user_mention = fam_from_mention(&d.state.threads[0], caller), cli_prompt_override = framed, turn_by = caller)
		} else {
			daemon_save_state(d)
			daemon_broadcast_state(d)
		}
		if split != "none" && len(split) > 0 {
			daemon_broadcast_split_pane(d, split, created_id, parent_id)
		}
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"session_id\":")
		json_write_str(&rb, created_id)
		strings.write_string(&rb, ",\"model_id\":")
		json_write_str(&rb, spec.id)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "split_pane":
		dir := json_obj_str(obj, "direction", "right")
		sid := json_obj_str(obj, "session_id", "")
		tsid := json_obj_str(obj, "target_session_id", "")
		if len(sid) > 0 {
			daemon_broadcast_split_pane(d, dir, sid, tsid)
		}
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"session_id\":")
		json_write_str(&rb, sid)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "set_parent":
		fam_set_parent_op(d, client_fd, obj) // term_family.odin

	case "tag_agent":
		if fam_tag_agent_op(d, client_fd, obj) do return // tagged from a terminal (term_family.odin)
		daemon_tag_agent_op(d, client_fd, obj) // group_chat.odin

	case "family_send", "family_continue": // family_daemon.odin
		daemon_fam_op(d, op, obj)

	case "relay_taken": // diri_wait_for_session returned this reply to the agent that asked (group_chat.odin)
		group_relay_taken(&d.state, json_obj_str(obj, "thread_id", ""), json_obj_str(obj, "child_session_id", ""))

	case "wait_on":
		daemon_wait_on_op(d, client_fd, obj) // group_wait.odin

	case "submit_result":
		daemon_submit_result_op(d, client_fd, obj) // session_result.odin

	case "report_to_parent":
		parent_id := json_obj_str(obj, "parent_session_id", "")
		child_id := json_obj_str(obj, "child_session_id", json_obj_str(obj, "session_id", ""))
		summary := strings.trim_space(json_obj_str(obj, "summary", ""))
		status := strings.trim_space(json_obj_str(obj, "status", "done"))
		delivered := false
		if len(summary) > 0 {
			if fam_report_op(d, parent_id, child_id, summary, obj) {
				delivered = true
			} else if pi := store_find_thread(&d.state, parent_id); pi >= 0 {
				sender_mid := model_default_id()
				ci := store_find_thread(&d.state, child_id)
				if ci >= 0 {
					sender_mid = d.state.threads[ci].model_id
				} else {
					sender_mid = fam_sender_model(child_id) // a terminal
				}
				text := summary
				if det := strings.trim_space(json_obj_str(obj, "details", "")); len(det) > 0 do text = fmt.tprintf("%s\n\n%s", summary, det)
				if status == "blocked" || status == "failed" do text = fmt.tprintf("(%s) %s", status, text)
				if fam_report_status_is_terminal(status) && ci >= 0 && len(d.state.threads[ci].result_schema) > 0 && len(d.state.threads[ci].result) > 0 {
					text = result_with_reply(&d.state.threads[ci], text)
				}
				append(&d.state.threads[pi].messages, Store_Message{
					from_user = false,
					model_id  = strings.clone(sender_mid),
					text      = strings.clone(text),
					mention   = Message_Mention_Info{
						relay            = true, // a report is for the parent's agent, not the person (group_chat.odin)
						agent_only       = true,
						sender_model_id  = strings.clone(sender_mid),
						reply_to_sender  = strings.clone(GROUP_FROM_REPORT),
						child_thread_id  = strings.clone(child_id),
						parent_thread_id = strings.clone(parent_id),
						is_cross_agent   = true,
					},
				})
				d.state.threads[pi].updated_at = diri_now_unix()
				d.state.threads[pi].relay_check = true
				daemon_save_state(d)
				daemon_broadcast_state(d)
				delivered = true
			}
		}
		if delivered && fam_report_status_is_terminal(status) {
			if ci := store_find_thread(&d.state, child_id); ci >= 0 {
				cth := &d.state.threads[ci]
				if len(cth.result_schema) == 0 || len(cth.result) > 0 {
					fam_turn_report_record(cth, parent_id)
					if pi := store_find_thread(&d.state, parent_id); pi >= 0 do _ = group_waits_remove(&d.state.threads[pi], child_id) // that was its answer (group_wait.odin)
				}
			}
		}
		daemon_send_line(client_fd, `{"ev":"mcp_result","ok":true}`)

	case "events_state":
		is_mcp := json_obj_bool(obj, "mcp", false)
		ev_line := daemon_build_events_state_event(d, is_mcp ? "mcp_result" : "events_state", context.temp_allocator)
		daemon_send_line(client_fd, ev_line)

	case "events_upsert_source":
		src_obj := obj
		if sv, has_s := obj["source"]; has_s {
			if so, is_so := sv.(json.Object); is_so {
				src_obj = so
			}
		}
		incoming := event_source_from_json(src_obj)
		if len(strings.trim_space(incoming.name)) == 0 {
			event_source_destroy(&incoming)
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":false,"error":"Missing source name"}`)
			return
		}
		idx := events_find_source_by_id(&d.events.config, incoming.id)
		if idx < 0 do idx = events_find_source_by_name(&d.events.config, incoming.name)
		if idx >= 0 {
			old := &d.events.config.sources[idx]
			// Preserve saved secrets when UI sends empty or redacted placeholder
			if len(incoming.secret) == 0 || incoming.secret == "••••••••" {
				delete(incoming.secret); incoming.secret = strings.clone(old.secret)
			}
			if len(incoming.app_token) == 0 || incoming.app_token == "••••••••" {
				delete(incoming.app_token); incoming.app_token = strings.clone(old.app_token)
			}
			if len(incoming.bot_token) == 0 || incoming.bot_token == "••••••••" {
				delete(incoming.bot_token); incoming.bot_token = strings.clone(old.bot_token)
			}
			if len(incoming.api_token) == 0 || incoming.api_token == "••••••••" {
				delete(incoming.api_token); incoming.api_token = strings.clone(old.api_token)
			}
			event_source_destroy(old)
			d.events.config.sources[idx] = incoming
		} else {
			if len(incoming.id) == 0 {
				d.events.next_seq += 1
				delete(incoming.id)
				incoming.id = fmt.aprintf("src-%d-%d", diri_now_unix(), d.events.next_seq)
			}
			append(&d.events.config.sources, incoming)
			idx = len(d.events.config.sources) - 1
		}
		saved_id := strings.clone(d.events.config.sources[idx].id, context.temp_allocator)
		events_sync_lazy_transports(&d.events)
		daemon_save_events_config(d)
		daemon_broadcast_events_state(d)
		setup_cards_reconcile_events(d)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"source_id\":")
		json_write_str(&rb, saved_id)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_delete_source":
		key := strings.trim_space(json_obj_str(obj, "id", json_obj_str(obj, "name", "")))
		idx := events_find_source_by_id(&d.events.config, key)
		if idx < 0 do idx = events_find_source_by_name(&d.events.config, key)
		if idx >= 0 {
			event_source_destroy(&d.events.config.sources[idx])
			ordered_remove(&d.events.config.sources, idx)
			events_sync_lazy_transports(&d.events)
			daemon_save_events_config(d)
			daemon_broadcast_events_state(d)
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":true}`)
		} else {
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":false,"error":"Source not found"}`)
		}

	case "events_upsert_route":
		rt_obj := obj
		if rv, has_r := obj["route"]; has_r {
			if ro, is_ro := rv.(json.Object); is_ro {
				rt_obj = ro
			}
		}
		incoming := event_route_from_json(rt_obj)
		if len(strings.trim_space(incoming.name)) == 0 {
			delete(incoming.name)
			incoming.name = fmt.aprintf("%s · %s", len(incoming.source_name) > 0 ? incoming.source_name : "*", len(incoming.event_glob) > 0 ? incoming.event_glob : "*")
		}
		idx := len(incoming.id) > 0 ? events_find_route_by_id(&d.events.config, incoming.id) : -1
		if idx >= 0 {
			event_route_destroy(&d.events.config.routes[idx])
			d.events.config.routes[idx] = incoming
		} else {
			if len(incoming.id) == 0 {
				d.events.next_seq += 1
				delete(incoming.id)
				incoming.id = fmt.aprintf("rt-%d-%d", diri_now_unix(), d.events.next_seq)
			}
			append(&d.events.config.routes, incoming)
			idx = len(d.events.config.routes) - 1
		}
		saved_id := strings.clone(d.events.config.routes[idx].id, context.temp_allocator)
		events_sync_lazy_transports(&d.events)
		daemon_save_events_config(d)
		daemon_broadcast_events_state(d)
		setup_cards_reconcile_events(d)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"route_id\":")
		json_write_str(&rb, saved_id)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_delete_route":
		rid := strings.trim_space(json_obj_str(obj, "id", json_obj_str(obj, "route_id", "")))
		if idx := events_find_route_by_id(&d.events.config, rid); idx >= 0 {
			event_route_destroy(&d.events.config.routes[idx])
			ordered_remove(&d.events.config.routes, idx)
			events_sync_lazy_transports(&d.events)
			daemon_save_events_config(d)
			daemon_broadcast_events_state(d)
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":true}`)
		} else {
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":false,"error":"Route not found"}`)
		}

	case "events_toggle_route":
		rid := strings.trim_space(json_obj_str(obj, "id", json_obj_str(obj, "route_id", "")))
		if idx := events_find_route_by_id(&d.events.config, rid); idx >= 0 {
			if _, has_en := obj["enabled"]; has_en {
				d.events.config.routes[idx].enabled = json_obj_bool(obj, "enabled", true)
			} else {
				d.events.config.routes[idx].enabled = !d.events.config.routes[idx].enabled
			}
			events_sync_lazy_transports(&d.events)
			daemon_save_events_config(d)
			daemon_broadcast_events_state(d)
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":true}`)
		} else {
			daemon_send_line(client_fd, `{"ev":"mcp_result","ok":false,"error":"Route not found"}`)
		}

	case "events_replay":
		lid := strings.trim_space(json_obj_str(obj, "log_id", json_obj_str(obj, "id", "")))
		ok_rp, disp := events_replay_log_entry(d, lid)
		daemon_broadcast_events_state(d)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":")
		strings.write_string(&rb, ok_rp ? "true" : "false")
		fmt.sbprintf(&rb, ",\"dispatched\":%d", disp)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_emit_test":
		prov := strings.trim_space(json_obj_str(obj, "provider", "webhook"))
		src_ov := strings.trim_space(json_obj_str(obj, "source_name", ""))
		disp, et := events_emit_synthetic_test(d, prov, src_ov)
		daemon_broadcast_events_state(d)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":true,\"dispatched\":")
		fmt.sbprintf(&rb, "%d,\"event_type\":", disp)
		json_write_str(&rb, et)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_reply":
		tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
		src_n := strings.trim_space(json_obj_str(obj, "source_name", ""))
		akind := outbound_action_parse(strings.trim_space(json_obj_str(obj, "action_kind", "")))
		tlabel := strings.trim_space(json_obj_str(obj, "target_label", ""))
		ch_url := strings.trim_space(json_obj_str(obj, "channel_or_url", ""))
		ref := strings.trim_space(json_obj_str(obj, "thread_ts_or_ref", ""))
		draft := json_obj_str(obj, "draft_text", json_obj_str(obj, "text", ""))
		res_j, ok_r := events_request_reply(d, tid, src_n, akind, tlabel, ch_url, ref, draft, context.temp_allocator, client_fd)
		daemon_broadcast_events_state(d)
		if len(res_j) == 0 do return // answered once it is sent (events_outbound.odin)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":")
		strings.write_string(&rb, ok_r ? "true" : "false")
		strings.write_string(&rb, ",\"result\":")
		strings.write_string(&rb, res_j)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_approve_action":
		aid := strings.trim_space(json_obj_str(obj, "approval_id", json_obj_str(obj, "id", "")))
		_, has_ed := obj["draft_text"]
		ed_txt := json_obj_str(obj, "draft_text", "")
		ok_a, err_a, later := events_approve_pending_action(d, aid, ed_txt, has_ed, client_fd)
		if later do return // answered once it is sent (events_outbound.odin)
		daemon_broadcast_events_state(d)
		rb: strings.Builder
		strings.builder_init(&rb, context.temp_allocator)
		strings.write_string(&rb, "{\"ev\":\"mcp_result\",\"ok\":")
		strings.write_string(&rb, ok_a ? "true" : "false")
		strings.write_string(&rb, ",\"error\":")
		json_write_str(&rb, err_a)
		strings.write_byte(&rb, '}')
		daemon_send_line(client_fd, strings.to_string(rb))

	case "events_dismiss_action":
		aid := strings.trim_space(json_obj_str(obj, "approval_id", json_obj_str(obj, "id", "")))
		ok_d := events_dismiss_pending_action(d, aid)
		daemon_broadcast_events_state(d)
		fmt_s := ok_d ? `{"ev":"mcp_result","ok":true}` : `{"ev":"mcp_result","ok":false}`
		daemon_send_line(client_fd, fmt_s)

	case "pane_context", "pane_context_reply": // side_panes.odin
		side_panes_daemon_op(d, client_fd, op, obj)
	case "cua_ask": // cua_ask.odin
		cua_ask_daemon_op(d, client_fd, obj)

	case "cua_live": // cua_live.odin
		cua_live_daemon_op(d, obj)

	case "approval_hook_answer": // approval_hook.odin
		daemon_handle_approval_hook_op(d, obj)

	case "events_reset_taint":
		tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
		ok_t := events_reset_thread_taint(d, tid)
		fmt_s := ok_t ? `{"ev":"mcp_result","ok":true}` : `{"ev":"mcp_result","ok":false}`
		daemon_send_line(client_fd, fmt_s)

	case "thread_link_add":
		tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 {
			if lv, ok := obj["link"].(json.Object); ok {
				if link, lok := thread_link_from_json_obj(lv); lok {
					if thread_links_upsert(&d.state.threads[tidx].links, link) {
						daemon_save_state(d)
						daemon_broadcast_state(d)
					}
					thread_link_destroy(&link)
				}
			}
		}

	case "thread_link_remove":
		tid := strings.trim_space(json_obj_str(obj, "thread_id", ""))
		if tidx := store_find_thread(&d.state, tid); tidx >= 0 {
			kind := forge_link_kind_parse(json_obj_str(obj, "kind", ""))
			host := json_obj_str(obj, "host", "")
			scope := json_obj_str(obj, "scope", "")
			key := json_obj_str(obj, "key", "")
			if thread_links_remove(&d.state.threads[tidx].links, kind, host, scope, key) {
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}

	case "evr_sources", "evr_routes", "evr_upsert", "evr_delete", "evr_runs", "evr_connect", "evr_update_source", "evr_delete_source", "evr_test_source": // events_mcp.odin
		daemon_send_line(client_fd, events_mcp_handle_op(d, op, obj))
	case "sched_state", "sched_upsert", "sched_delete", "sched_set", "sched_run_now", "sched_seen", "sched_import": // schedules_daemon.odin
		daemon_sched_op(d, client_fd, op, obj)
	case "agent_defaults_get", "agent_defaults_set": // agent_defaults.odin
		daemon_send_line(client_fd, agent_defaults_daemon_handle_op(op, obj))
		if op == "agent_defaults_set" && d.prewarm.active do prewarm_clear(d)
	case "accounts_get", "accounts_refresh", "accounts_rotate", "accounts_use", "accounts_add", "accounts_remove": // accounts.odin
		_ = accounts_daemon_handle_op(d, client_fd, op, obj)

	case "phone_state", "phone_set", "phone_rotate", "phone_remove_device": // phone_settings.odin
		phone_daemon_op(d, client_fd, op, obj)

	case "wtc_get", "wtc_set", "wtc_sweep": // worktree_cleanup_daemon.odin
		wtc_daemon_op(d, client_fd, op, obj)

	case "pr_watch_set", "pr_link", "pr_watch_poll_now": // pr_watch_daemon.odin
		pr_watch_daemon_op(d, client_fd, op, obj)

	case "context_ask": // context_usage.odin
		ctx_daemon_handle_ask(d, obj)
	case "commands_get": // agent_commands.odin
		cmd_daemon_get(d, client_fd, obj)

	case "mcpx_get", "mcpx_upsert", "mcpx_delete", "mcpx_settings", "mcpx_signin", "mcpx_signin_cancel", "mcpx_signin_password", "mcpx_signout", "mcpx_check", "mcpx_import", "mcpx_import_one", "mcpx_connect_all": // mcpx_service.odin
		// Changes come from the app; agents ask through mcpx_tool, which the person approves.
		if op == "mcpx_get" || mcpx_client_is_app(d, client_fd) do _ = mcpx_daemon_handle_op(d, client_fd, op, obj)
	case "plugins_changed": // plugin_agents.odin
		if mcpx_client_is_app(d, client_fd) do plugins_daemon_sync(d, by_person = true)
	case "mcpx_tool": // mcpx_ask.odin
		mcpx_tool_op(d, client_fd, obj)
	case "mcpx_answer":
		mcpx_answer_op(d, client_fd, obj)
	case "mcpx_elicit_answer": // mcpx_elicit.odin
		mcpx_elicit_answer_op(d, client_fd, obj)
	case "setup_search", "setup_request": // setup_card.odin
		daemon_send_line(client_fd, setup_mcp_handle_op(d, op, obj))
	case "setup_card_action": // setup_card.odin
		if mcpx_client_is_app(d, client_fd) do setup_card_handle_app_action(d, obj)

	case "shutdown", "hello", "daemon_status", "daemon_upgrade", "ping": // daemon_handoff.odin
		_ = daemon_handoff_handle_op(d, client_fd, op, obj)
	}
}

daemon_demote_text_into_steps :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message) {
	tr := strings.trim_space(msg.text)
	if len(tr) == 0 do return
	// Preserve the full, unstripped markdown prose in a `.Narration` Tool_Detail so the work log
	// renders rich interleaved markdown blocks in chronological order (headings, lists, code, links)
	// while keeping a concise single-line summary in `msg.steps` for legacy/search compatibility.
	first := tr
	if nl := strings.index_byte(first, '\n'); nl >= 0 do first = strings.trim_space(first[:nl])
	if len(first) > 220 {
		k := 220
		for k > 0 && (first[k] & 0xC0) == 0x80 do k -= 1
		first = first[:k]
	}
	if len(first) == 0 do first = "Note"
	sidx := len(msg.steps)
	if msg_step_append(msg, first, {kind = .Narration}) {
		daemon_broadcast_step(d, th.id, job.msg_idx, first, {kind = .Narration})
		det := Tool_Detail{
			msg_idx   = job.msg_idx,
			step_idx  = sidx,
			tool_name = "Narration",
			kind      = .Narration,
			status    = .Done,
			output    = tr,
		}
		tool_detail_upsert(th.id, det, false)
		daemon_broadcast_tool_detail(d, th.id, det)
	}
	// Clear ephemeral pre-tool prose out of the final trailing reply slot
	delete(msg.text)
	msg.text = strings.clone("")
	job.turn_text_start = 0
	job.need_para_break = false
	daemon_broadcast_replace_text(d, th.id, job.msg_idx, "")
}

daemon_record_or_upgrade_tool_step :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, tu_in: Stream_Tool_Use) {
	tu := tu_in
	if len(tu.label) == 0 do return
	// Whatever comes through here is a tool; a driver that did not name the kind has a label for it.
	if tu.meta.kind == .Unknown || tu.meta.kind == .Narration do tu.meta.kind = step_tool_kind_from_label(tu.label)
	// Claude and the Codex server name their tools; of the others' only the kind is known (undo_send.odin).
	if tu.meta.kind == .Other && job.provider != .Claude && job.codex == nil && subagent_record_kind(tu.label) == 0 do msg.undo_tool_started = true
	// If this tool_use ID was already added at content_block_start, upgrade it in-place with rich details!
	if len(tu.id) > 0 {
		for i in 0 ..< job.tool_step_count {
			ref := &job.tool_steps[i]
			if ref.id_len == len(tu.id) && string(ref.id_buf[:ref.id_len]) == tu.id {
				if ref.step_idx >= 0 && ref.step_idx < len(msg.steps) {
					tu.label = subagent_keep_stamp(tu.label, msg.steps[ref.step_idx], diri_now_unix()) // subagents.odin
					old_meta := step_meta_at(msg.steps[:], msg.step_meta[:], ref.step_idx)
					if msg.steps[ref.step_idx] != tu.label || old_meta != tu.meta {
						delete(msg.steps[ref.step_idx])
						msg.steps[ref.step_idx] = strings.clone(tu.label)
						msg_step_meta_set(msg, ref.step_idx, tu.meta)
						daemon_broadcast_replace_step(d, th.id, job.msg_idx, ref.step_idx, tu.label, tu.meta)
					}
					if tu.has_detail {
						det := tu.detail
						det.msg_idx = job.msg_idx
						det.step_idx = ref.step_idx
						tool_detail_upsert(th.id, det, false)
						daemon_broadcast_tool_detail(d, th.id, det)
					}
				}
				return
			}
		}
	}
	tu.label = subagent_keep_stamp(tu.label, "", diri_now_unix()) // subagents.odin
	// Avoid consecutive duplicate identical step labels
	if len(msg.steps) > 0 && msg.steps[len(msg.steps) - 1] == tu.label {
		return
	}
	sidx := len(msg.steps)
	append(&msg.steps, strings.clone(tu.label))
	msg_step_meta_set(msg, sidx, tu.meta)
	daemon_broadcast_step(d, th.id, job.msg_idx, tu.label, tu.meta)
	if tu.has_detail {
		det := tu.detail
		det.msg_idx = job.msg_idx
		det.step_idx = sidx
		tool_detail_upsert(th.id, det, false)
		daemon_broadcast_tool_detail(d, th.id, det)
	}
	if len(tu.id) > 0 && job.tool_step_count < len(job.tool_steps) {
		ref := &job.tool_steps[job.tool_step_count]
		n := min(len(tu.id), len(ref.id_buf))
		copy(ref.id_buf[:n], tu.id[:n])
		ref.id_len = n
		ref.step_idx = sidx
		job.tool_step_count += 1
	}
}

daemon_apply_tool_result :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, res: Stream_Tool_Result) {
	if len(res.tool_id) == 0 do return
	sidx := -1
	for i in 0 ..< job.tool_step_count {
		ref := &job.tool_steps[i]
		if ref.id_len == len(res.tool_id) && string(ref.id_buf[:ref.id_len]) == res.tool_id {
			sidx = ref.step_idx
			break
		}
	}
	if sidx < 0 || sidx >= len(msg.steps) do return
	meta := step_meta_at(msg.steps[:], msg.step_meta[:], sidx)
	st := res.is_error ? Step_Status.Failed : Step_Status.Done
	if res.has_exit && res.exit_code != 0 do st = .Failed
	meta.status = st
	if res.has_exit {
		meta.exit_code = res.exit_code
		meta.has_exit = true
	}
	msg_step_meta_set(msg, sidx, meta)
	daemon_broadcast_replace_step(d, th.id, job.msg_idx, sidx, msg.steps[sidx], meta)
	det := Tool_Detail{
		msg_idx          = job.msg_idx,
		step_idx         = sidx,
		tool_id          = res.tool_id,
		kind             = meta.kind,
		status           = st,
		output           = res.output,
		output_truncated = res.truncated,
		exit_code        = res.exit_code,
		has_exit         = res.has_exit,
		images           = res.images,
	}
	tool_detail_upsert(th.id, det, false)
	if merged, ok := tool_detail_get(th.id, job.msg_idx, sidx); ok {
		daemon_broadcast_tool_detail(d, th.id, merged)
	}
}

daemon_process_job_line :: proc(d: ^Daemon, job: ^Daemon_Job, raw_line: string) {
	if job.drain_only do return
	cua_turn_line(job, raw_line) // cua_trace.odin: tool start/end timestamps
	if job.pi != nil {
		pi_job_line(d, job, raw_line) // JSONL RPC (pi_driver.odin)
		return
	}
	if job.acp != nil {
		acp_job_line(d, job, raw_line) // JSON-RPC (acp_driver.odin; Gemini too, gemini_acp.odin)
		return
	}
	if job.codex != nil {
		codex_server_job_line(d, job, len(job.remote_host) > 0 ? remote_chat_clean_line(raw_line) : raw_line) // JSON-RPC (codex_server.odin)
		return
	}
	line := raw_line
	if len(job.remote_host) > 0 {
		line = remote_chat_clean_line(raw_line)
		// The PTY carries stderr too: keep the CLI's own words for the error line.
		if !strings.has_prefix(line, "{") {
			if t := strings.trim_space(line); len(t) > 0 && len(job.err_buf) < 4096 {
				if len(job.err_buf) > 0 do append(&job.err_buf, '\n')
				append(&job.err_buf, ..transmute([]u8)t[:min(len(t), 4096 - len(job.err_buf))])
			}
			return
		}
		if line == REMOTE_CHAT_GAP {
			remote_chat_on_gap(d, job)
			return
		}
	}
	if job.provider == .Claude && (live_claude_line(d, job, line) || ask_daemon_claude_line(d, job, line)) do return
	if limit_daemon_on_line(d, job, line) do return // usage_limit.odin: a limit is not reply text or an error
	ev, ok := parse_provider_stream_line(job.provider, line, context.temp_allocator)
	if !ok do return
	if job.provider == .Grok do grok_stream_thought(job, &ev) // grok_build.odin
	defer if ev.is_done && job.provider == .Claude do live_claude_turn_over(d, job) // live_turns.odin
	if job.provider == .Codex && strings.contains(line, "collab") do job.live.saw_sub = true
	agent_events_ingest_daemon(d, job.thread_id, job.provider, line)
	if !ev.subagent_only && (len(ev.text_delta) > 0 || ev.tool_use_count > 0 || (job.provider == .Grok && len(ev.thinking_delta) > 0) || len(ev.step_label) > 0 || len(ev.final_result_text) > 0 || len(ev.fallback_full_text) > 0 || len(ev.error_text) > 0) {
		live_on_output(d, job)
		if job.provider == .Claude do claude_refresh_lock_on_progress(&job.refresh_lock)
	} else if job.provider == .Claude && (ev.is_done || len(ev.thinking_text) > 0 || ev.has_tool_use) {
		claude_refresh_lock_on_progress(&job.refresh_lock)
	}

	tidx := store_find_thread_near(&d.state, job.thread_id, &job.thread_at)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	msg := &th.messages[job.msg_idx]

	if len(ev.session_id) > 0 && fork_takes_sid(th, job.provider, &ev) {
		thread_set_provider_sid(th, job.provider, ev.session_id)
		turn_resume_on_sid(d, th, job.provider, ev.session_id)
	}
	if job.provider == .Claude && !ev.subagent_only {
		if len(ev.claude_uuid) > 0 {
			delete(msg.claude_uuid)
			msg.claude_uuid = strings.clone(ev.claude_uuid)
		}
		if ev.new_block || len(ev.claude_uuid) > 0 || (ev.is_done && len(ev.error_text) == 0) do claude_resume_clear(th)
	}
	if ev.tool_acts do msg.undo_tool_started = true
	daemon_usage_on_line(d, th, job.provider, line, limit_job_account(&job.limit))
	if job.provider == .Claude do claude_compaction_line(d, th, job.msg_idx, line) // compaction.odin
	if ev.duration_ms > 0 {
		job.duration_ms = ev.duration_ms
	}

	if ev.new_block && len(msg.text) > 0 {
		job.need_para_break = true
	}

	if ev.retry_ms > 0 do daemon_broadcast_retry(d, th.id, ev.retry_ms) // turn_stream.odin
	if len(ev.thinking_text) > 0 && !ev.subagent_only && !turn_thinking_done(d, th, job, msg, ev.thinking_text) {
		sidx := len(msg.steps)
		first_line := clip_step_text(ev.thinking_text, 88)
		if len(first_line) == 0 do first_line = "Thought"
		tmeta := Step_Meta{kind = .Thinking, status = .Done}
		if msg_step_append(msg, first_line, tmeta) {
			daemon_broadcast_step(d, th.id, job.msg_idx, first_line, tmeta)
			det := Tool_Detail{
				msg_idx   = job.msg_idx,
				step_idx  = sidx,
				tool_name = "Thinking",
				kind      = .Thinking,
				status    = .Done,
				output    = ev.thinking_text,
			}
			tool_detail_upsert(th.id, det, false)
			daemon_broadcast_tool_detail(d, th.id, det)
		}
	}

	// Tool activity detected: fold any pre-tool narration cleanly into `steps` and record/upgrade every tool step!
	if ev.has_tool_use || ev.tool_use_count > 0 {
		job.had_tool_steps = true
		if len(msg.text) > 0 && !ev.subagent_only {
			daemon_demote_text_into_steps(d, th, job, msg)
		}
		at := job.msg_idx
		for ti in 0 ..< ev.tool_use_count {
			// A subagent's steps go to the reply that started it, which may be an earlier one.
			if home := subagent_home(th, ev.tool_uses[ti].label); home >= 0 do job.msg_idx = home
			daemon_record_or_upgrade_tool_step(d, th, job, &th.messages[job.msg_idx], ev.tool_uses[ti])
			job.msg_idx = at
		}
	} else if len(ev.step_label) > 0 {
		if len(msg.text) > 0 {
			job.need_para_break = true
		}
		meta := ev.step_meta
		if meta.kind == .Unknown do meta.kind = step_kind_guess(ev.step_label)
		if msg_step_append(msg, ev.step_label, meta) do daemon_broadcast_step(d, th.id, job.msg_idx, ev.step_label, meta)
	}

	if !ev.subagent_only do turn_typing_on_event(d, th, job, msg, &ev) // turn_stream.odin

	for ri in 0 ..< ev.tool_result_count {
		daemon_apply_tool_result(d, th, job, msg, ev.tool_results[ri])
	}

	if len(ev.subagent_result) > 0 do daemon_apply_subagent_result(d, th, job, ev.subagent_result) // subagents.odin

	if len(ev.text_delta) > 0 {
		job.got_text_delta = true
		delta_out := ev.text_delta
		if job.need_para_break && len(msg.text) > 0 && msg.text[len(msg.text) - 1] != '\n' && ev.text_delta[0] != '\n' {
			delta_out = fmt.tprintf("\n\n%s", ev.text_delta)
			job.turn_text_start = len(msg.text) + 2
		} else if job.need_para_break {
			job.turn_text_start = len(msg.text)
		}
		job.need_para_break = false
		store_message_append_text(msg, delta_out)
		daemon_broadcast_delta(d, th.id, job.msg_idx, delta_out)
	} else if ev.is_done && len(ev.final_result_text) > 0 {
		// Unconditionally replace ephemeral streaming text with the authoritative final result!
		clean_final := strings.trim_space(ev.final_result_text)
		if len(clean_final) > 0 && clean_final != msg.text { // streamed whole: the apps have it
			delete(msg.text)
			msg.text = strings.clone(clean_final)
			daemon_broadcast_replace_text(d, th.id, job.msg_idx, msg.text)
		}
	} else if len(ev.fallback_full_text) > 0 && !job.got_text_delta && !ev.has_tool_use {
		job.got_text_delta = true
		delete(msg.text)
		msg.text = strings.clone(ev.fallback_full_text)
		daemon_broadcast_delta(d, th.id, job.msg_idx, ev.fallback_full_text)
	}

	if ev.is_done || len(ev.error_text) > 0 do job.failed = len(ev.error_text) > 0
	if len(ev.error_text) > 0 {
		delete(th.last_error)
		th.last_error = strings.clone(ev.error_text)
	}
}

// Reads the whole lines in job.out_buf and leaves what is left of the last one. No line ends before `from`.
daemon_read_job_lines :: proc(d: ^Daemon, job: ^Daemon_Job, from: int) {
	start, scan := 0, from
	for {
		rel := strings.index_byte(string(job.out_buf[scan:]), '\n')
		if rel < 0 do break
		nl := scan + rel
		daemon_process_job_line(d, job, string(job.out_buf[start:nl]))
		start = nl + 1
		scan = start
	}
	if start == 0 do return
	copy(job.out_buf[:], job.out_buf[start:])
	resize(&job.out_buf, len(job.out_buf) - start)
}

daemon_drain_job_pipes :: proc(d: ^Daemon, job: ^Daemon_Job) {
	tmp: [4096]u8
	// Drain stdout NDJSON lines
	if job.stdout_fd >= 0 {
		for {
			n := diri_fd_read_nonblock(job.stdout_fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				if len(job.remote_host) > 0 {
					job.remote_seen = true
					if job.remote_replay do remote_chat_replay_starts(d, job)
				}
				scan := len(job.out_buf)
				append(&job.out_buf, ..tmp[:n])
				daemon_read_job_lines(d, job, scan)
			} else if n < 0 {
				// EOF: flush any trailing partial line
				if len(job.out_buf) > 0 {
					daemon_process_job_line(d, job, string(job.out_buf[:]))
					clear(&job.out_buf)
				}
				diri_fd_close(job.stdout_fd)
				job.stdout_fd = -1
				break
			} else {
				break
			}
		}
	}

	// Drain stderr (captured for error reporting, never mixed into JSONL stdout!)
	if job.stderr_fd >= 0 {
		for {
			n := diri_fd_read_nonblock(job.stderr_fd, raw_data(tmp[:]), i32(len(tmp)))
			if n > 0 {
				if len(job.err_buf) < 4096 {
					take := min(int(n), 4096 - len(job.err_buf))
					append(&job.err_buf, ..tmp[:take])
				}
			} else if n < 0 {
				diri_fd_close(job.stderr_fd)
				job.stderr_fd = -1
				break
			} else {
				break
			}
		}
	}
}

RELAY_ERROR_MAX :: 600 // bytes of a child's error its parent gets; the child's own chat has the rest

// Formats a concise completion notice for `diri_open_session(notify_on_completion=true)`.
daemon_format_completion_notice :: proc(child_id, title, outcome, detail: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	t := strings.trim_space(title)
	if len(t) > 0 {
		fmt.sbprintf(&sb, `Session "%s" (%s) finished: %s.`, t, child_id, outcome)
	} else {
		fmt.sbprintf(&sb, `Session %s finished: %s.`, child_id, outcome)
	}
	if d := strings.trim_space(detail); len(d) > 0 {
		clipped := clip_utf8(d, 240)
		strings.write_string(&sb, "\n")
		strings.write_string(&sb, clipped)
	}
	return strings.to_string(sb)
}

// Delivers a concise, idempotent completion wake-up notice back to the caller session when a child
// launched with `notify_on_completion=true` finishes its run.
daemon_notify_completion_on_finish :: proc(d: ^Daemon, child_id: string, stopped_by_user: bool, exit_code: i32) -> bool {
	if d == nil || len(child_id) == 0 do return false
	tidx := store_find_thread(&d.state, child_id)
	if tidx < 0 do return false
	th := &d.state.threads[tidx]
	if !th.notify_on_completion || th.notify_completion_sent do return false
	if len(th.notify_caller_id) == 0 || th.notify_caller_id == th.id do return false
	if th.limit.resume_at > 0 do return false // paused on usage limit: notify once the resumed run finishes
	if fam_turn_reported(th, th.notify_caller_id) {
		th.notify_completion_sent = true
		return false
	}

	th.notify_completion_sent = true

	outcome := "completed"
	detail := ""
	if stopped_by_user {
		outcome = "stopped"
	} else if exit_code != 0 || len(strings.trim_space(th.last_error)) > 0 {
		outcome = "failed"
		detail = strings.clone(th.last_error, context.temp_allocator)
	}
	caller_id := strings.clone(th.notify_caller_id, context.temp_allocator)
	cid := strings.clone(th.id, context.temp_allocator)
	title := strings.clone(th.title, context.temp_allocator)
	mid := strings.clone(len(th.model_id) > 0 ? th.model_id : model_default_id(), context.temp_allocator)

	notice := daemon_format_completion_notice(cid, title, outcome, detail, context.temp_allocator)
	if len(th.result_schema) > 0 do notice = fmt.tprintf("%s\n%s", notice, result_with_reply(th, ""))
	// Deliver to either a terminal caller (via fam_post) or a chat caller (as an agent-only relay
	// message that wakes the caller via daemon_relay_pump).
	if fam_post(d, caller_id, cid, notice, .Finished) do return true
	pidx := store_find_thread(&d.state, caller_id)
	if pidx < 0 do return false
	group_relay_post(d, caller_id, cid, mid, notice, .Finished, agent_only = true)
	return true
}

// Multi-agent workflow: a finished child's reply goes into its parent's chat. Returns the child's thread
// again, since the parent's list may have moved it.
daemon_deliver_to_parent :: proc(d: ^Daemon, job: ^Daemon_Job) -> ^Store_Thread {
	tidx := store_find_thread(&d.state, job.thread_id)
	th := &d.state.threads[tidx]
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return th
	msg := &th.messages[job.msg_idx]
	// Multi-agent iMessage workflow: if this is an indented child session with a parent,
	// automatically deliver the child's final reply back into the parent chat!
	// Group chat: fill the reply block posted when the agent was tagged (group_chat.odin).
	if len(th.parent_id) > 0 && group_settle_child_turn(&d.state, th.id, msg.text, msg.worked_secs, job.exit_code != 0 ? clip_utf8(th.last_error, RELAY_ERROR_MAX) : "", msg.steps[:], msg.step_meta[:]) {
		tidx = store_find_thread(&d.state, job.thread_id)
		th = &d.state.threads[tidx]
		msg = &th.messages[job.msg_idx]
	} else if !(th.notify_completion_sent && th.notify_caller_id == th.parent_id) && !fam_turn_reported(th, th.parent_id) {
		if relay, failed := daemon_child_reply_kind(th, job, msg); relay && !job.stopped_by_user && (len(strings.trim_space(msg.text)) > 0 || failed || len(th.result_schema) > 0) {
		// Untagged: only the parent's agent asked, so only it gets the reply. Nothing is drawn in the
		// person's chat, and a turn the person ran in the child's own chat isn't sent up at all.
		parent_id_copy := strings.clone(th.parent_id, context.temp_allocator)
		child_id_copy := strings.clone(th.id, context.temp_allocator)
		child_mid_copy := strings.clone(th.model_id, context.temp_allocator)
		reply_txt := strings.clone(result_with_reply(th, msg.text), context.temp_allocator)
		err_txt := strings.clone(failed ? clip_utf8(th.last_error, RELAY_ERROR_MAX) : "", context.temp_allocator)
		prompt_preview := ""
		reply_sender := "You"
		if job.msg_idx - 1 >= 0 && th.messages[job.msg_idx - 1].from_user {
			raw_p := strings.trim_space(th.messages[job.msg_idx - 1].text)
			// Strip leading `@Handle ` so preview reads cleanly ("can u say hi")
			if strings.has_prefix(raw_p, "@") {
				if sp := strings.index_byte(raw_p, ' '); sp > 0 && sp + 1 < len(raw_p) {
					raw_p = strings.trim_space(raw_p[sp + 1:])
				}
			}
			prompt_preview = raw_p
			if len(prompt_preview) > 72 do prompt_preview = prompt_preview[:72]
		}
		if pidx := store_find_thread(&d.state, parent_id_copy); pidx >= 0 {
			pth := &d.state.threads[pidx]
			// Use the actual sender of the tagged prompt (You vs @Model)
			if len(pth.messages) > 0 {
				pm := &pth.messages[len(pth.messages) - 1]
				if pm.mention.is_cross_agent && len(pm.mention.reply_to_sender) > 0 && !group_agent_only(pm) {
					reply_sender = pm.mention.reply_to_sender
				}
			}
			append(&pth.messages, Store_Message{
				from_user   = false,
				model_id    = strings.clone(child_mid_copy),
				text        = strings.clone(reply_txt),
				worked_secs = msg.worked_secs,
				mention     = Message_Mention_Info{
					sender_model_id  = strings.clone(child_mid_copy),
					reply_to_sender  = strings.clone(reply_sender),
					reply_to_preview = strings.clone(prompt_preview),
					child_thread_id  = strings.clone(child_id_copy),
					parent_thread_id = strings.clone(parent_id_copy),
					is_cross_agent   = true,
					relay            = relay, // daemon_relay_pump (group_chat.odin)
					agent_only       = true,
					failed           = failed,
					error_text       = strings.clone(err_txt),
				},
			})
			pth.updated_at = diri_now_unix()
			new_parent_len := len(pth.messages)
			// Refresh th pointer after possible threads/messages mutation
			tidx = store_find_thread(&d.state, job.thread_id)
			if tidx >= 0 {
				th = &d.state.threads[tidx]
				if th.parent_synced_msg_count == new_parent_len - 1 {
					th.parent_synced_msg_count = new_parent_len
				}
			}
		}
		}
	}
	th = &d.state.threads[store_find_thread(&d.state, job.thread_id)]
	if len(th.parent_id) > 0 do group_relay_check(&d.state, th.parent_id) // group_chat.odin
	// It answered something one of its children asked: the answer goes back down (group_chat.odin).
	if by := th.turn_by; !job.stopped_by_user && len(by) > 0 && by != th.parent_id && !fam_turn_reported(th, by) && group_relative(d, th, by) {
		if txt := strings.trim_space(th.messages[job.msg_idx].text); len(txt) > 0 {
			group_relay_post(d, strings.clone(by, context.temp_allocator), strings.clone(th.id, context.temp_allocator), strings.clone(th.model_id, context.temp_allocator), strings.clone(txt, context.temp_allocator), .Reply)
			th = &d.state.threads[store_find_thread(&d.state, job.thread_id)]
		}
	}
	return th
}

// A child's finished turn: whether its parent's agent asked for it (and so gets the reply, or the
// failure), and whether it failed without a word.
@(private = "file")
daemon_child_reply_kind :: proc(th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message) -> (relay, failed: bool) {
	relay = len(th.parent_id) > 0 && th.turn_by == th.parent_id // the parent's agent started it, not the person
	failed = job.exit_code != 0 && len(strings.trim_space(msg.text)) == 0 && len(th.last_error) > 0
	return
}

daemon_set_worked :: proc(job: ^Daemon_Job, msg: ^Store_Message) {
	if job.duration_ms > 0 {
		msg.worked_secs = max(1, int((job.duration_ms + 500) / 1000))
	} else if job.started_at > 0 {
		elapsed := int(diri_now_unix() - job.started_at)
		if elapsed > 0 || len(msg.steps) > 0 do msg.worked_secs = max(1, elapsed)
	}
}

daemon_finish_job :: proc(d: ^Daemon, job: ^Daemon_Job) -> (drain_tid: string) {
	if len(job.remote_host) > 0 do if ti := store_find_thread(&d.state, job.thread_id); ti >= 0 do remote_chat_note_clear(&d.state.threads[ti], job)
	if job.live.idle do return live_finish(d, job) // its turn ended earlier (live_turns.odin)
	cua_turn_end(job, job.model_id, job.stopped_by_user ? "stopped" : (job.exit_code != 0 ? "error" : "ok")) // cua_trace.odin
	acp_job_before_finish(d, job) // acp_driver.odin
	codex_server_job_before_finish(d, job) // codex_server.odin
	pi_job_before_finish(d, job) // pi_driver.odin
	checkpoint_turn_end(job.thread_id)
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx >= 0 {
		th := &d.state.threads[tidx]
		th.running = false
		th.updated_at = diri_now_unix()
		if !job.stopped_by_user && job.exit_code == 0 {
			th.last_provider = job.provider
		}
		if !job.stopped_by_user && job.exit_code != 0 && job.provider == .Claude do fork_parent_gone(th, string(job.err_buf[:]))

		if job.msg_idx >= 0 && job.msg_idx < len(th.messages) {
			msg := &th.messages[job.msg_idx]
			daemon_set_worked(job, msg)
			if job.stopped_by_user {
				if len(msg.text) == 0 {
					delete(msg.text)
					msg.text = strings.clone("(Stopped)")
				}
			} else if job.exit_code != 0 && len(th.last_error) == 0 {
				err_str := chat_error_clean(clip_utf8(string(job.err_buf[:]), 4095)) // all of it: the chat folds a long one (chat_error_card.odin)
				if len(err_str) > 0 {
					th.last_error = strings.clone(err_str)
				} else {
					th.last_error = fmt.aprintf("Agent exited with code %d", job.exit_code)
				}
			}

			live_note_unread(d, th, job) // live_turns.odin
		}
		th.relay_check = true // its turn ended: replies that came meanwhile go now (group_chat.odin)
		limit_daemon_on_finish(d, th, job) // usage_limit.odin: pause or switch accounts, not an error
		// Paused for a limit, it isn't done: whoever asked hears once, when the resumed turn ends.
		if th.limit.resume_at == 0 {
			_ = daemon_notify_completion_on_finish(d, th.id, job.stopped_by_user, job.exit_code)
			th = daemon_deliver_to_parent(d, job)
		}
		auto_resume_on_finish(th, job, diri_now_unix()) // auto_resume.odin: the agent was killed
		fam_turn_finished(d, th, job) // term_family.odin: the reply, when a terminal asked for it
		if th.limit.resume_at == 0 do fam_turn_report_clear(th)
		// app-server streams context and async questions (codex_server.odin); only exec needs the rollout
		if job.codex == nil do daemon_usage_on_job_finish(d, th, job.provider, limit_job_account(&job.limit))
		ask_on_job_gone(d, job)
		if job.codex == nil do ask_codex_after_job(d, job)
		journal_daemon_turn_end(d, th, job) // thread_journal.odin
		turn_resume_on_finish(d, th.id, !job.stopped_by_user && job.exit_code == 0) // turn_resume.odin
		pr_watch_on_turn_finish(d, th, job.msg_idx) // pr_watch_daemon.odin
		events_on_turn_finish(d, th, job.msg_idx, job.stopped_by_user) // events_chat_guard.odin
		daemon_save_soon(d) // daemon_fleet.odin
		daemon_broadcast_done(d, th, job.msg_idx)
		daemon_state_soon(d)
		if job.exit_code == 0 && len(job.live.suggestion) > 0 && (job.acp == nil || job.acp.stop_reason == "end_turn") {
			prompt_suggestion_emit(d, job, job.live.suggestion)
		}
		suggest_claude_start(d, job) // suggest_claude.odin
		// Auto-drain next queued message ONLY after a natural turn completion
		// (never immediately after user clicked Stop — queued items stay safely in the tray!).
		// With the connection gone they stay too: each would fail the same way, one after another, and
		// none be answered (auto_resume.odin).
		if !job.stopped_by_user && !auto_resume_holds_queue(th, job) && len(th.queued) > 0 && th.limit.resume_at == 0 && th.auto.at == 0 {
			drain_tid = strings.clone(th.id, context.temp_allocator)
		}
		if job.provider == .Claude && !job.stopped_by_user && !job.failed && job.exit_code == 0 && !job.limit.hit && live_unread(job) == 0 && len(drain_tid) == 0 {
			bg_compact_maybe_start(d, tidx, job) // bg_compaction.odin
		}
	}
	return drain_tid
}

// Repairs legacy multi-step Claude messages where older daemon runs glued consecutive
// assistant turns without paragraph breaks (e.g. "code.Still tracing:", "`alpha-ux`.I fixed").
// Strictly preserves fenced code blocks, inline code, URLs, and normal prose.
repair_glued_claude_text :: proc(src: string, allocator := context.allocator) -> (out: string, changed: bool) {
	if len(src) < 120 do return "", false

	is_glued_boundary :: proc(s: string, i: int) -> bool {
		if i <= 0 || i + 2 >= len(s) do return false
		c := s[i]
		if c != '.' && c != '!' && c != '?' do return false
		prev := s[i - 1]
		prev_ok := (prev >= 'a' && prev <= 'z') || prev == ')' || prev == '`'
		if !prev_ok do return false
		nxt := s[i + 1]
		if nxt < 'A' || nxt > 'Z' do return false
		nxt2 := s[i + 2]
		return (nxt2 >= 'a' && nxt2 <= 'z') || nxt2 == ' '
	}

	// Pass 1: count glued turn boundaries outside code blocks, inline code, and URLs
	count := 0
	in_fence := false
	in_code := false
	i := 0
	for i < len(src) {
		if !in_code && (i == 0 || src[i - 1] == '\n') && strings.has_prefix(src[i:], "```") {
			in_fence = !in_fence
			i += 3
			continue
		}
		if in_fence {
			i += 1
			continue
		}
		if src[i] == '`' {
			in_code = !in_code
			i += 1
			continue
		}
		if in_code {
			i += 1
			continue
		}
		if strings.has_prefix(src[i:], "http://") || strings.has_prefix(src[i:], "https://") {
			for i < len(src) && src[i] > ' ' do i += 1
			continue
		}
		if is_glued_boundary(src, i) {
			count += 1
		}
		i += 1
	}

	if count < 3 do return "", false

	// Pass 2: insert clean `\n\n` breaks after each glued turn boundary
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	in_fence = false
	in_code = false
	i = 0
	for i < len(src) {
		if !in_code && (i == 0 || src[i - 1] == '\n') && strings.has_prefix(src[i:], "```") {
			in_fence = !in_fence
			strings.write_string(&sb, "```")
			i += 3
			continue
		}
		if in_fence {
			strings.write_byte(&sb, src[i])
			i += 1
			continue
		}
		if src[i] == '`' {
			in_code = !in_code
			strings.write_byte(&sb, '`')
			i += 1
			continue
		}
		if in_code {
			strings.write_byte(&sb, src[i])
			i += 1
			continue
		}
		if strings.has_prefix(src[i:], "http://") || strings.has_prefix(src[i:], "https://") {
			start := i
			for i < len(src) && src[i] > ' ' do i += 1
			strings.write_string(&sb, src[start:i])
			continue
		}
		strings.write_byte(&sb, src[i])
		if is_glued_boundary(src, i) {
			strings.write_string(&sb, "\n\n")
		}
		i += 1
	}
	return strings.to_string(sb), true
}

// Parses ISO-8601 UTC timestamp ("2026-12-02T17:52:51.079Z") -> approximate seconds-of-year/epoch delta.
@(private = "file")
parse_iso8601_secs :: proc(ts: string) -> (i64, bool) {
	// Format: YYYY-MM-DDTHH:MM:SS...
	if len(ts) < 19 || ts[4] != '-' || ts[7] != '-' || ts[13] != ':' || ts[16] != ':' do return 0, false
	y, oy := strconv.parse_int(ts[0:4])
	mo, omo := strconv.parse_int(ts[5:7])
	d, od := strconv.parse_int(ts[8:10])
	h, oh := strconv.parse_int(ts[11:13])
	mi, omi := strconv.parse_int(ts[14:16])
	s, os_ok := strconv.parse_int(ts[17:19])
	if !oy || !omo || !od || !oh || !omi || !os_ok do return 0, false
	days := i64(y) * 365 + i64(mo) * 31 + i64(d)
	return days * 86400 + i64(h) * 3600 + i64(mi) * 60 + i64(s), true
}

// Tier 1 Backfill: Locate ~/.claude/projects/*/<claude_sid>.jsonl and reconstruct clean
// Fluid timeline (exact worked_secs, rich tool steps + pre-tool narrations, and strictly final response!).
@(private = "file")
daemon_backfill_from_claude_jsonl :: proc(claude_sid: string, msg: ^Store_Message) -> bool {
	if len(claude_sid) < 8 do return false
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return false
	proj_root := fmt.tprintf("%s/.claude/projects", home)
	entries, derr := os.read_all_directory_by_path(proj_root, context.temp_allocator)
	if derr != nil do return false

	target_path := ""
	for ent in entries {
		if ent.type != .Directory do continue
		cand := fmt.tprintf("%s/%s/%s.jsonl", proj_root, ent.name, claude_sid)
		if os.exists(cand) {
			target_path = cand
			break
		}
	}
	if len(target_path) == 0 do return false

	raw, rerr := os.read_entire_file_from_path(target_path, context.allocator)
	if rerr != nil || len(raw) == 0 do return false
	defer delete(raw)

	first_ts: i64 = 0
	last_ts: i64 = 0
	new_steps := make([dynamic]string, 0, 32, context.allocator)
	last_assistant_text := ""
	pending_narration := ""

	rest := string(raw)
	for line in strings.split_lines_iterator(&rest) {
		tr := strings.trim_space(line)
		if len(tr) < 2 || tr[0] != '{' do continue
		val, jerr := json.parse(transmute([]u8)tr)
		if jerr != .None do continue
		obj, is_o := val.(json.Object)
		if !is_o {
			json.destroy_value(val)
			continue
		}
		if ts_s := json_obj_str(obj, "timestamp", ""); len(ts_s) >= 19 {
			if tsec, ok_t := parse_iso8601_secs(ts_s); ok_t {
				if first_ts == 0 || tsec < first_ts do first_ts = tsec
				if tsec > last_ts do last_ts = tsec
			}
		}
		if json_obj_str(obj, "type", "") == "assistant" {
			if mv, has_m := obj["message"]; has_m {
				if mobj, is_mo := mv.(json.Object); is_mo {
					if cv, has_c := mobj["content"]; has_c {
						if carr, is_ca := cv.(json.Array); is_ca {
							has_tu := false
							text_sb: strings.Builder
							strings.builder_init(&text_sb, context.temp_allocator)
							for item in carr {
								cobj, is_co := item.(json.Object)
								if !is_co do continue
								ct := json_obj_str(cobj, "type", "")
								if ct == "text" {
									txt := strings.trim_space(json_obj_str(cobj, "text", ""))
									if len(txt) > 0 {
										if strings.builder_len(text_sb) > 0 do strings.write_string(&text_sb, "\n\n")
										strings.write_string(&text_sb, txt)
									}
								} else if ct == "tool_use" {
									has_tu = true
								}
							}

							cur_txt := strings.trim_space(strings.to_string(text_sb))
							// If a previous narration existed and we now have more work/text, fold it into steps
							if len(pending_narration) > 0 && (has_tu || len(cur_txt) > 0) {
								snip := pending_narration
								if nl := strings.index_byte(snip, '\n'); nl >= 0 do snip = strings.trim_space(snip[:nl])
								if len(snip) > 220 do snip = snip[:220]
								if len(snip) > 0 && (len(new_steps) == 0 || new_steps[len(new_steps) - 1] != snip) {
									append(&new_steps, strings.clone(snip))
								}
								delete(pending_narration)
								pending_narration = ""
							}

							if has_tu {
								// Any text in this same assistant message before tools is an intermediate narration
								if len(cur_txt) > 0 {
									snip := cur_txt
									if nl := strings.index_byte(snip, '\n'); nl >= 0 do snip = strings.trim_space(snip[:nl])
									if len(snip) > 220 do snip = snip[:220]
									if len(snip) > 0 && (len(new_steps) == 0 || new_steps[len(new_steps) - 1] != snip) {
										append(&new_steps, strings.clone(snip))
									}
								}
								for item in carr {
									cobj, is_co := item.(json.Object)
									if !is_co do continue
									if json_obj_str(cobj, "type", "") != "tool_use" do continue
									tname := json_obj_str(cobj, "name", "")
									in_obj: json.Object
									has_in := false
									if iv, ok_i := cobj["input"]; ok_i {
										if io, is_io := iv.(json.Object); is_io {
											in_obj = io
											has_in = true
										}
									}
									lbl := format_claude_tool_step(tname, in_obj, has_in, context.temp_allocator)
									if len(lbl) > 0 && (len(new_steps) == 0 || new_steps[len(new_steps) - 1] != lbl) {
										append(&new_steps, strings.clone(lbl))
									}
								}
							} else if len(cur_txt) > 0 {
								delete(pending_narration)
								pending_narration = strings.clone(cur_txt)
								delete(last_assistant_text)
								last_assistant_text = strings.clone(cur_txt)
							}
						}
					}
				}
			}
		}
		json.destroy_value(val)
	}
	delete(pending_narration)

	if len(last_assistant_text) == 0 || len(new_steps) == 0 {
		delete(last_assistant_text)
		for s in new_steps do delete(s)
		delete(new_steps)
		return false
	}

	delete(msg.text)
	msg.text = last_assistant_text
	for s in msg.steps do delete(s)
	delete(msg.steps)
	msg.steps = new_steps
	msg_step_meta_reset(msg) // kinds no longer line up; labels say
	if last_ts > first_ts && first_ts > 0 {
		msg.worked_secs = int(last_ts - first_ts)
	}
	return true
}

daemon_message_needs_timeline_migration :: proc(m: ^Store_Message) -> bool {
	if m.from_user || len(m.steps) < 2 do return false
	if subagent_steps_have_records(m.steps[:]) do return false // the flat transcript backfill would drop them
	if m.worked_secs == 0 do return true
	for s in m.steps {
		if s == "Reasoning through response" || strings.has_prefix(s, "Using Bash") || strings.has_prefix(s, "Using ToolSearch") {
			return true
		}
	}
	return false
}

daemon_repair_legacy_messages :: proc(d: ^Daemon) {
	repaired := false
	for &th in d.state.threads {
		// Find last assistant message index for Tier 1 Claude JSONL backfill
		last_asst := -1
		for &m, mi in th.messages {
			if !m.from_user do last_asst = mi
		}
		if last_asst >= 0 && len(th.claude_sid) > 0 && daemon_message_needs_timeline_migration(&th.messages[last_asst]) {
			if daemon_backfill_from_claude_jsonl(th.claude_sid, &th.messages[last_asst]) {
				repaired = true
			}
		}

		// Tier 2 fallback for any remaining glued multi-step messages without a Claude JSONL
		for &m in th.messages {
			if m.from_user || len(m.steps) < 3 || len(m.text) < 120 do continue
			if fixed, ok := repair_glued_claude_text(m.text); ok {
				delete(m.text)
				m.text = fixed
				repaired = true
			}
			// Filter noisy "Reasoning through response" / "Using ToolSearch" spam from legacy steps
			si := 0
			for si < len(m.steps) {
				if m.steps[si] == "Reasoning through response" || m.steps[si] == "Using ToolSearch" {
					delete(m.steps[si])
					ordered_remove(&m.steps, si)
					if si < len(m.step_meta) do ordered_remove(&m.step_meta, si)
					repaired = true
				} else {
					si += 1
				}
			}
		}
	}
	if repaired {
		daemon_save_state(d)
	}
}

// Drains every running turn's output and finishes the ones that ended (local pid or host).
daemon_poll_jobs :: proc(d: ^Daemon) {
	ji := 0
	full := fleet_full_turn(d) // daemon_fleet.odin
	exits := !d.fleet.on || (full && diri_proc_any_exited() != 0)
	for ji < len(d.jobs) {
		if !full && !d.jobs[ji].ready && d.jobs[ji].stdout_fd >= 0 {
			ji += 1
			continue
		}
		if d.jobs[ji].ready || !d.fleet.on do daemon_drain_job_pipes(d, &d.jobs[ji])
		d.jobs[ji].ready = false
		if d.jobs[ji].acp != nil do acp_job_tick(d, &d.jobs[ji]) // acp_driver.odin
		if d.jobs[ji].codex != nil do codex_server_job_tick(d, &d.jobs[ji]) // codex_server.odin
		if d.jobs[ji].pi != nil do pi_job_tick(d, &d.jobs[ji]) // pi_driver.odin
		live_tick(d, &d.jobs[ji]) // live_turns.odin
		if d.jobs[ji].live.drain {
			// The main turn ended while its subagents run on: the next queued message goes now.
			d.jobs[ji].live.drain = false
			n := len(d.jobs)
			_ = daemon_maybe_drain_next_queued(d, strings.clone(d.jobs[ji].thread_id, context.temp_allocator))
			if len(d.jobs) != n || d.jobs[ji].pid == 0 do continue
		}
		daemon_job_term_tick(&d.jobs[ji])
		if !d.jobs[ji].exited && len(d.jobs[ji].remote_host) > 0 {
			j := &d.jobs[ji]
			if remote_chat_eof_tick(j) {
				// Ended by Diri after `result`: everything the turn said is already read.
				j.exited = true
				j.exit_code = 0
				if j.stdout_fd >= 0 {diri_fd_close(j.stdout_fd); j.stdout_fd = -1}
			} else if done, code, msg := remote_chat_poll(j.remote_host, j.remote_sid, &j.offline_since, j.remote_seen); done {
				j.exited = true
				j.exit_code = code
				if len(msg) > 0 && len(j.err_buf) == 0 do append(&j.err_buf, ..transmute([]u8)msg)
				remote_chat_kill(j.remote_host, j.remote_sid)
				// A turn that never connected has no stream to drain.
				if code == -1 && j.stdout_fd >= 0 && j.offline_since != 0 {
					diri_fd_close(j.stdout_fd)
					j.stdout_fd = -1
				}
			} else {
				remote_chat_offline_note(d, j)
			}
		} else if !d.jobs[ji].exited && (exits || d.jobs[ji].stdout_fd < 0) {
			ec: i32 = 0
			wr := diri_proc_wait_nonblock(d.jobs[ji].pid, &ec)
			if wr != 0 {
				d.jobs[ji].exited = true
				d.jobs[ji].exit_code = ec
				// Final pipe drain after child exit
				daemon_drain_job_pipes(d, &d.jobs[ji])
			}
		}
		if d.jobs[ji].exited && d.jobs[ji].stdout_fd < 0 {
			drain_tid := daemon_finish_job(d, &d.jobs[ji])
			daemon_job_destroy(&d.jobs[ji])
			ordered_remove(&d.jobs, ji)
			if len(drain_tid) > 0 {
				_ = daemon_maybe_drain_next_queued(d, drain_tid)
			}
		} else {
			ji += 1
		}
	}
	daemon_queue_pump(d) // followup_queue.odin
	t3_tick(d) // t3_import.odin
	daemon_wait_pump(d) // group_wait.odin
	daemon_relay_pump(d) // group_chat.odin: after drains, so the person's queued messages go first
	remote_turns_sync(d) // remote_chat_adopt.odin
	journal_daemon_tick(d) // thread_journal.odin
	if len(d.jobs) > 0 do approvals_daemon_tick(d) // approvals.odin: stale requests time out
}

DAEMON_QUIET_MS :: i64(1000)

// How long a loop turn may wait for something to come in. Output and requests end the wait by
// themselves, so the short wait is only for what goes by time: text held back for a moment while
// it streams, and an agent that closed its output and is about to exit. `full`: some agents may
// have had no room in the poll list, so nothing wakes the loop for them.
daemon_wait_ms :: proc(d: ^Daemon, now, busy_ms: i64, full: bool) -> i32 {
	if len(d.title_jobs) > 0 || len(d.events.pending_debounces) > 0 || len(d.schedules.gates) > 0 || claude_refresh_gate_active(d) do return 25
	if d.t3.job != nil do return 1
	for &s in d.suggest_jobs do if s.stdout_fd < 0 do return 25 // about to exit
	for &bc in d.bg_compacts do if bc.status == .Running && bc.stdout_fd < 0 do return 25 // about to exit
	if len(d.jobs) == 0 do return 250
	if full || now - busy_ms < DAEMON_QUIET_MS do return 25
	for &j in d.jobs do if j.stdout_fd < 0 do return 25
	return 250
}

daemon_run :: proc(sock_path, state_path: string) -> int {
	when ODIN_TEST {
		if dlife_refuse_owner_path(sock_path) do return 1 // daemon_life.odin
	}
	diri_posix_ignore_sigpipe()
	// One daemon per socket, decided before anything is read or written. Two starting at once (the
	// app and its reconnect, two windows, a CLI) used to both find the socket free, and the second
	// unlinked the first one's: whoever had connected to the first was left on a daemon nobody else
	// could reach. An upgrade's exec and a rehome wait longer: the old image is letting go of it.
	lock_wait: i32 = len(g_daemon_resume_handoff) > 0 || g_daemon_started_by == "rehome" ? 15_000 : 3_000
	lock_fd := diri_lock_file_wait(strings.clone_to_cstring(daemon_lock_path(sock_path), context.temp_allocator), lock_wait)
	if lock_fd == -1 {
		dlife_not_started(sock_path, "another daemon is starting or already serves this socket") // daemon_life.odin
		return 0
	}
	g_daemon_lock_fd = lock_fd
	defer {
		if g_daemon_lock_fd >= 0 do diri_fd_close(g_daemon_lock_fd)
		g_daemon_lock_fd = -1
	}
	temp_arena_use_pages() // bg_temp.odin
	// Agents started before the login-shell PATH is captured wait for this file themselves (#1604).
	// Beside the socket: one per daemon, not in backups, and gone when the daemon stops.
	login_path_file := fmt.aprintf("%s.login-path", sock_path) // heap: the loop frees the temp allocator
	if !strings.has_prefix(login_path_file, "/") { // agents run in other dirs
		if wd, err := os.get_working_directory(context.temp_allocator); err == nil {
			abs := fmt.aprintf("%s/%s", wd, login_path_file)
			delete(login_path_file)
			login_path_file = abs
		}
	}
	shell_env_publish_to(login_path_file)
	defer {
		_ = os.remove(login_path_file)
		delete(login_path_file)
	}
	shell_env_prewarm()
	crash_arm(dl_private_dir(state_path, sock_path), "daemon") // crash_reports.odin

	d: Daemon
	d.listen_fd = -1
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	d.sock_path = sock_path
	d.state_path = state_path
	g_daemon_out = &d // daemon_out.odin: client writes queue instead of blocking
	g_daemon_out_loop = true
	defer {g_daemon_out = nil; g_daemon_out_loop = false}
	store_state_init(&d.state)
	events_engine_init(
		&d.events,
		diri_default_events_config_path(context.temp_allocator),
		diri_default_events_log_path(context.temp_allocator),
	)
	defer {
		events_engine_destroy(&d.events)
		for &c in d.clients {
			diri_fd_close(c.fd)
			delete(c.rx_buf)
			delete(c.tx)
			delete(c.part)
		}
		delete(d.clients)
		state_tail_sent_destroy(&d)
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		prewarm_clear(&d)
		side_daemon_drop(&d)
		suggest_claude_drop(&d)
		bg_compact_drop(&d) // bg_compaction.odin
		for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
		delete(d.title_jobs)
		claude_refresh_gate_destroy(&d) // claude_refresh_lock.odin
		delete(d.reap_pids); delete(d.reap_hard)
		for &u in d.closed_undo do store_thread_destroy(&u.thread)
		delete(d.closed_undo)
		for rid in d.closed_redo do delete(rid)
		delete(d.closed_redo)
		if d.listen_fd >= 0 do diri_fd_close(d.listen_fd)
		store_state_destroy(&d.state)
		journal_daemon_close(&d)
		turn_resume_daemon_destroy(&d.turn_resume)
		d1_takeover_close(&d) // diri1_takeover.odin
		sched_engine_destroy(&d.schedules)
		remote_chat_shutdown()
	}

	is_owner_daemon := dlife_is_home_daemon(sock_path) // daemon_life.odin
	if len(state_path) > 0 {
		_ = store_state_open(state_path, &d.state)
		daemon_repair_legacy_messages(&d)
		daemon_handoff_resume(&d) // adopts agents from an upgrade handoff, if any
		remote_kills_boot(d.state_path) // remote_kills.odin
		_ = remote_turns_adopt(&d) // remote_chat_adopt.odin: turns still running on their hosts
		journal_daemon_boot(&d)   // threads missing from state.json come back (thread_journal.odin)
		_, _, _ = turn_resume_daemon_boot(&d) // turn_resume.odin: reconcile interrupted turns
		if group_repair_pending(&d.state) > 0 do daemon_save_state(&d) // group_chat.odin
		if chat_efforts_daemon_boot(&d) do daemon_save_state(&d) // chat_effort.odin
		for &th in d.state.threads do th.relay_check = group_relay_due(&th) >= 0 // replies owed before the restart
		ask_daemon_boot(&d)
		daemon_sched_boot(&d) // schedules_daemon.odin
		if is_owner_daemon {
			when !ODIN_TEST do hand_back_return(&d, diri_data_dir(context.temp_allocator), d1m_dir()) // hand_back.odin: before anything runs
			when !ODIN_TEST do d1_takeover_boot(&d, d1m_dir(), true) // diri1_takeover.odin
		}
		limit_daemon_boot(&d) // usage_limit.odin
		auto_resume_boot(&d)  // auto_resume.odin
		_ = approvals_daemon_boot(&d)
		approvals_acp_install() // ACP permission requests become approval cards (approvals_acp.odin)
	}
	accounts_daemon_boot(&d) // accounts.odin
	wtc_daemon_boot(&d, is_owner_daemon) // worktree_cleanup_daemon.odin
	defer wtc_daemon_shutdown()
	defer proc_res_daemon_shutdown(&d) // proc_resources.odin
	pr_watch_daemon_boot(&d, is_owner_daemon) // pr_watch_daemon.odin
	defer pr_watch_daemon_shutdown()

	// Owned cstring: the main loop calls free_all(context.temp_allocator) every tick, and csock is
	// passed to diri_unlink_file after the loop exits.
	csock := strings.clone_to_cstring(sock_path)
	defer delete(csock)
	lfd := d.listen_fd >= 0 ? d.listen_fd : diri_uds_listen(csock) // a handoff keeps the bound socket
	if lfd == -2 {
		// Another daemon is already serving this socket!
		dlife_not_started(sock_path, "another daemon already serves this socket") // daemon_life.odin
		return 0
	}
	if lfd < 0 {
		dlife_not_started(sock_path, "couldn't listen on the socket")
		return 1
	}
	d.listen_fd = lfd
	watched_fd := lfd
	// Only now that this daemon owns the socket, and before any turn resumes (agents_live.odin).
	_ = agents_live_sweep(&d)
	sock_ino := daemon_sock_inode(sock_path)
	last_sock_check := time.tick_now()
	last_details_rest := time.tick_now()
	dlife_begin(&d) // daemon_life.odin: start line, and how the previous daemon ended
	defer dlife_end(&d)
	when !ODIN_TEST do crash_test_from_env("daemon") // crash_reports.odin: end-to-end test only
	if !dterm_service_start(sock_path, state_path) do dlog("terminal socket unavailable; terminals run in the app") // dterm_daemon.odin
	defer {
		dterm_service_stop(false)
		if is_owner_daemon do hand_back_daemon(&d) // hand_back.odin
	}
	if is_owner_daemon do phone_boot(&d) // phone_net.odin: the iPhone app's API, when it is on
	defer phone_stop()
	defer phone_new_halt() // phone_new_project.odin
	if is_owner_daemon {
		mcpx_boot(diri_data_dir(context.temp_allocator), sock_path) // mcpx_service.odin: shared MCP + built-in /mcp/_diri
		plugin_skills_sweep() // plugin_agents.odin
		plugins_daemon_sync(&d)
	} else if slash := strings.last_index_byte(sock_path, '/'); slash > 0 {
		mcpx_boot(sock_path[:slash], sock_path) // isolated per-daemon HTTP MCP for bench/private daemons
	}
	defer mcpx_shutdown()
	dterm_catch_sigterm()
	daemon_launchd_sweep(sock_path) // daemon_launchd.odin: finished jobs of earlier daemons
	out_pending := false
	busy_ms: i64 // when something last came in (diri_awake_ms)

	poll_fds: [dynamic]i32
	poll_ready: [dynamic]u8
	defer {delete(poll_fds); delete(poll_ready)}
	rx_tmp: [4096]u8
	soon_ms: i32 = -1 // when fleet_flush wants to run again
	d.fleet.on = true
	defer d.fleet.on = false
	remote_look_start(&d) // remote_look.odin
	defer remote_look_stop(&d)
	defer keep_awake_set(&d.keep_awake, false) // keep_awake.odin: on this thread, where it was taken

	for !d.quit_requested {
		if dterm_sigterm_seen() { // shutdown or logout: save and go (dterm_daemon.odin)
			daemon_save_state(&d, now = true)
			if save_kept_any() do _ = save_kept_retry(now = true)
			if len(g_dlife_exit_reason) == 0 do g_dlife_exit_reason = "signal 15 (SIGTERM: logout, restart, launchctl or kill)"
			break
		}
		clear(&poll_fds)
		append(&poll_fds, d.listen_fd)
		c_start := i32(len(poll_fds))
		for &c in d.clients do append(&poll_fds, c.fd)
		hold_ms := fleet_hold_ms(&d) // daemon_fleet.odin
		if hold_ms == 0 {
			for &j in d.jobs {
				if j.stdout_fd >= 0 do append(&poll_fds, j.stdout_fd)
				if j.stderr_fd >= 0 do append(&poll_fds, j.stderr_fd)
			}
		}
		for &tj in d.title_jobs {
			if tj.stdout_fd >= 0 do append(&poll_fds, tj.stdout_fd)
			if tj.stderr_fd >= 0 do append(&poll_fds, tj.stderr_fd)
		}
		for &s in d.suggest_jobs {
			if s.stdout_fd >= 0 do append(&poll_fds, s.stdout_fd)
			if s.stderr_fd >= 0 do append(&poll_fds, s.stderr_fd)
		}
		for &bc in d.bg_compacts {
			if bc.status != .Running do continue
			if bc.stdout_fd >= 0 do append(&poll_fds, bc.stdout_fd)
			if bc.stderr_fd >= 0 do append(&poll_fds, bc.stderr_fd)
		}
		for &a in d.side_asks {
			if a.stdout_fd >= 0 do append(&poll_fds, a.stdout_fd)
			if a.stderr_fd >= 0 do append(&poll_fds, a.stderr_fd)
		}
		if d.prewarm.active && d.prewarm.stdout_fd >= 0 do append(&poll_fds, d.prewarm.stdout_fd)
		if wfd := diri_webhook_server_listen_fd(); wfd >= 0 do append(&poll_fds, wfd)
		d1_slot, phone_slot, mcpx_slot := -1, -1, -1
		if kfd := d1_takeover_fd(&d); kfd >= 0 { // diri1_takeover.odin
			d1_slot = len(poll_fds)
			append(&poll_fds, kfd)
		}
		if pfd := phone_daemon_fd(); pfd >= 0 { // phone_net.odin
			phone_slot = len(poll_fds)
			append(&poll_fds, pfd)
		}
		if mfd := mcpx_daemon_fd(); mfd >= 0 { // mcpx_service.odin
			mcpx_slot = len(poll_fds)
			append(&poll_fds, mfd)
		}
		look_slot := -1
		if d.look.net_fd >= 0 { // remote_look.odin
			look_slot = len(poll_fds)
			append(&poll_fds, d.look.net_fd)
		}
		nfds := i32(len(poll_fds))
		w_start := len(poll_fds) // agent stdin waiting to be written, at the end (daemon_out.odin)
		daemon_stdin_poll_fds(&poll_fds)
		resize(&poll_ready, len(poll_fds))

		timeout_ms := daemon_wait_ms(&d, diri_awake_ms(), busy_ms, false)
		if out_pending do timeout_ms = 250 // POLLOUT wakes the loop when a lagging client can take more
		if hold_ms > 0 do timeout_ms = min(timeout_ms, hold_ms)
		if soon_ms >= 0 do timeout_ms = min(timeout_ms, soon_ms)
		if greet_ms := daemon_greet_tick(&d); greet_ms >= 0 do timeout_ms = min(timeout_ms, greet_ms) // daemon_greet.odin
		daemon_out_poll(&d, poll_fds[:], c_start, timeout_ms, poll_ready[:], w_start) // daemon_out.odin
		daemon_sleep_tick(&d, diri_now_unix(), diri_awake_ms()) // the wait above is where a sleep falls; sleep_watch.odin
		if look_slot >= 0 && poll_ready[look_slot] != 0 do remote_look_net(&d)
		remote_look_tick(&d, diri_awake_ms())
		for r in poll_ready[:] do if r != 0 {
			busy_ms = diri_awake_ms()
			break
		}
		if hold_ms == 0 && len(d.jobs) > 0 {
			d.fleet.jobs_at = time.tick_now()
			at := int(c_start) + len(d.clients) // the same order as above
			for &j in d.jobs {
				j.ready = false
				if j.stdout_fd >= 0 {j.ready = poll_ready[at] != 0; at += 1}
				if j.stderr_fd >= 0 {j.ready = j.ready || poll_ready[at] != 0; at += 1}
			}
		}

		// 1. Accept any new GUI / TUI clients
		if poll_ready[0] != 0 {
			for {
				cfd := diri_uds_accept(d.listen_fd)
				if cfd < 0 do break
				append(&d.clients, Daemon_Client_Conn{fd = cfd, tx = daemon_out_queue(), waiting = true, came = time.tick_now()})
			}
		}

		if phone_slot >= 0 && poll_ready[phone_slot] != 0 do phone_daemon_tick(&d)
		if mcpx_slot >= 0 && poll_ready[mcpx_slot] != 0 do mcpx_daemon_tick(&d)

		// 2. Drain client commands
		ci := 0
		for ci < len(d.clients) {
			slot := c_start + i32(ci)
			if slot < nfds && poll_ready[slot] == 0 {
				ci += 1
				continue
			}
			closed := false
			cfd := d.clients[ci].fd
			turn_started := time.tick_now()
			read_loop: for {
				if time.tick_since(turn_started) > FLEET_CLIENT_BUDGET do break // the rest is still in the socket
				n := diri_fd_read_nonblock(d.clients[ci].fd, raw_data(rx_tmp[:]), i32(len(rx_tmp)))
				if n > 0 {
					append(&d.clients[ci].rx_buf, ..rx_tmp[:n])
					for {
						nl := rx_line_end(d.clients[ci].rx_buf[:], &d.clients[ci].rx_seen)
						if nl < 0 do break
						line := strings.clone(string(d.clients[ci].rx_buf[:nl]), context.temp_allocator)
						if nl + 1 < len(d.clients[ci].rx_buf) {
							copy(d.clients[ci].rx_buf[:], d.clients[ci].rx_buf[nl + 1:])
							resize(&d.clients[ci].rx_buf, len(d.clients[ci].rx_buf) - (nl + 1))
						} else {
							clear(&d.clients[ci].rx_buf)
						}
						d.fleet.touched = true
						greeted, rest := daemon_greet_line(&d, cfd, line) // daemon_greet.odin
						if !greeted do daemon_handle_client_line(&d, cfd, line)
						if rest do daemon_greet_after(&d, cfd)
						// A broadcast inside that line may have dropped clients (this one included):
						// find this connection again before touching d.clients[ci].
						if ci >= len(d.clients) || d.clients[ci].fd != cfd {
							ci = daemon_client_index(&d, cfd)
							if ci < 0 do break read_loop
						}
					}
				} else if n < 0 {
					closed = true
					break
				} else {
					break
				}
			}
			if closed {
				cua_ask_client_gone(&d, d.clients[ci].fd) // cua_ask.odin
				mcpx_ask_client_gone(&d, d.clients[ci].fd) // mcpx_ask.odin
				events_outbound_client_gone(d.clients[ci].fd)
				side_panes_client_gone(d.clients[ci].fd) // side_panes.odin
				diri_fd_close(d.clients[ci].fd)
				delete(d.clients[ci].rx_buf)
				delete(d.clients[ci].tx)
				delete(d.clients[ci].part)
				ordered_remove(&d.clients, ci)
			} else {
				ci += 1
			}
		}

		// 3. Poll running agent jobs
		g_daemon_out_batch = len(d.jobs) > FLEET_PACE_JOBS // one write per client for the whole round
		daemon_poll_jobs(&d)
		g_daemon_out_batch = false
		agents_live_tick(&d) // agents_live.odin
		keep_awake_tick(&d, diri_awake_ms()) // keep_awake.odin
		prewarm_tick(&d) // daemon_prewarm.odin
		limit_daemon_tick(&d) // usage_limit.odin: resume at the reset
		auto_resume_tick(&d)  // auto_resume.odin
		codex_server_retry_pump(&d) // codex_server.odin: an approved blocked call tries again
		_ = turn_resume_daemon_tick(&d) // turn_resume.odin: bounded auto-resume after restart/OOM/update
		fam_daemon_tick(&d) // term_family.odin: terminals as sessions
		mcpx_proactive_refresh_tick() // mcpx_oauth.odin: proactive OAuth token background refresh
		remote_chat_gc(d.jobs[:])
		remote_kills_tick(d.state_path) // remote_kills.odin

		// 3b. Non-blocking reap of superseded steer child PIDs (zero zombies!)
		daemon_reap_hard_tick(&d)
		ri := 0
		for ri < len(d.reap_pids) {
			ec: i32 = 0
			if diri_proc_wait_nonblock(d.reap_pids[ri], &ec) != 0 {
				ordered_remove(&d.reap_pids, ri)
			} else {
				ri += 1
			}
		}

		// 4. Poll async LLM auto-title jobs (non-blocking!)
		tji := 0
		for tji < len(d.title_jobs) {
			tj := &d.title_jobs[tji]
			if tj.stdout_fd >= 0 {
				for {
					n := diri_fd_read_nonblock(tj.stdout_fd, raw_data(rx_tmp[:]), i32(len(rx_tmp)))
					if n > 0 {
						claude_refresh_lock_on_progress(&tj.refresh_lock)
						if len(tj.out_buf) < 512 {
							take := min(int(n), 512 - len(tj.out_buf))
							append(&tj.out_buf, ..rx_tmp[:take])
						}
					} else if n < 0 {
						diri_fd_close(tj.stdout_fd)
						tj.stdout_fd = -1
						break
					} else {
						break
					}
				}
			}
			if tj.stderr_fd >= 0 {
				for {
					n := diri_fd_read_nonblock(tj.stderr_fd, raw_data(rx_tmp[:]), i32(len(rx_tmp)))
					if n < 0 {
						diri_fd_close(tj.stderr_fd)
						tj.stderr_fd = -1
						break
					} else if n == 0 {
						break
					}
				}
			}
			if !tj.exited {
				ec: i32 = 0
				if diri_proc_wait_nonblock(tj.pid, &ec) != 0 {
					tj.exited = true
					tj.exit_code = ec
				}
			}
			if tj.exited && tj.stdout_fd < 0 {
				if tj.exit_code == 0 && len(tj.out_buf) > 0 {
					if clean_t, ok := sanitize_generated_title(string(tj.out_buf[:]), context.allocator); ok {
						if tidx := store_find_thread(&d.state, tj.thread_id); tidx >= 0 && !d.state.threads[tidx].named {
							delete(d.state.threads[tidx].title)
							d.state.threads[tidx].title = clean_t
							journal_daemon_title(&d, tj.thread_id, clean_t)
							daemon_save_state(&d)
							daemon_broadcast_state(&d)
						} else {
							delete(clean_t)
						}
					}
				}
				daemon_title_job_destroy(tj)
				ordered_remove(&d.title_jobs, tji)
			} else {
				tji += 1
			}
		}

		side_daemon_tick(&d) // side_chat_daemon.odin
		suggest_claude_tick(&d) // suggest_claude.odin
		bg_compact_tick(&d) // bg_compaction.odin
		claude_refresh_gate_tick(&d) // claude_refresh_lock.odin

		// 5. Reactive Event Engine tick (non-blocking webhooks, Slack Socket Mode, debounces, local triggers!)
		events_tick(&d)
		if d1_slot >= 0 && poll_ready[d1_slot] != 0 do d1_takeover_ready(&d) // diri1_takeover.odin
		sched_tick(&d) // schedules_daemon.odin
		wtc_daemon_tick(&d) // worktree_cleanup_daemon.odin
		proc_res_daemon_tick(&d) // proc_resources.odin
		pr_watch_daemon_tick(&d) // pr_watch_daemon.odin
		if d.events.state_dirty {
			d.events.state_dirty = false
			daemon_broadcast_events_state(&d)
			setup_cards_reconcile_events(&d)
		}

		soon_ms = fleet_flush(&d) // daemon_fleet.odin
		if is := save_trouble(); is != d.save_trouble { // save_keep.odin: the app says so while it lasts
			d.save_trouble = is
			daemon_broadcast_state(&d)
		}

		// 6. Flush client output queues; close dead / runaway clients (daemon_out.odin)
		out_pending = daemon_out_flush(&d)
		daemon_out_reap(&d)
		_ = daemon_stdin_flush() // agent stdin queues; their fds are in the poll set


		now_tick := time.tick_now()
		if d.listen_fd != watched_fd {
			watched_fd = d.listen_fd
			sock_ino = d.listen_fd >= 0 ? daemon_sock_inode(sock_path) : 0
		}
		if sock_ino != 0 && d.listen_fd >= 0 && !d.quit_requested && time.tick_diff(last_sock_check, now_tick) >= 5 * time.Second {
			last_sock_check = now_tick
			if !daemon_sock_matches(sock_path, sock_ino) && len(d.clients) == 0 && len(d.jobs) == 0 && len(d.title_jobs) == 0 && dterm_running_count() == 0 {
				daemon_save_state(&d, now = true)
				g_dlife_exit_reason = "socket removed or replaced"
				break
			}
		}

		events_outbound_pump(&d)
		if daemon_rest_tick(&d, now_tick) {
			fds, ready := [1]i32{d.listen_fd}, [1]u8{}
			_ = diri_fd_poll(raw_data(fds[:]), 1, 0, raw_data(ready[:]))
			if ready[0] == 0 { // nobody is connecting right now
				daemon_save_state(&d, now = true)
				g_dlife_exit_reason = "the app is closed and nothing is running (daemon_rest.odin)"
				break
			}
		}
		if time.tick_diff(last_details_rest, now_tick) >= time.Minute {
			last_details_rest = now_tick
			tool_details_rest()
		}

		free_all(context.temp_allocator)
	}
	if !g_dlife_rehomed { // its replacement already reads and writes these files
		if d.fleet.turns.due do tr_flush(&d, true)
		if d.fleet.save.due || d.state_save.waiting do daemon_save_state(&d, now = true)
	}
	events_outbound_drain(&d, 3 * time.Second) // --daemon-stop waits 5 s
	_ = daemon_out_flush(&d) // a shutdown reply should still reach its CLI

	if sock_ino == 0 || daemon_sock_matches(sock_path, sock_ino) {
		diri_unlink_file(csock)
	}
	return 0
}

g_daemon_lock_fd: i32 = -1 // daemon_run's lock; dlife_rehome lets go of it for its replacement

daemon_lock_path :: proc(sock_path: string) -> string {
	return fmt.tprintf("%s.lock", sock_path)
}

daemon_sock_inode :: proc(path: string) -> u64 {
	if len(path) == 0 do return 0
	when ODIN_OS == .Windows {
		return 0 // no inode to compare: the socket is always removed on the way out
	} else {
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return 0
		return u64(st.st_ino)
	}
}

daemon_sock_matches :: proc(path: string, expected_ino: u64) -> bool {
	return expected_ino != 0 && daemon_sock_inode(path) == expected_ino
}

@(test)
test_provisional_and_generated_thread_titles :: proc(t: ^testing.T) {
	// Raw Slack URL prompt shouldn't dump ugly URL into provisional title
	p1 := clean_provisional_title("fix this https://anaralabsteam.slack.com/archives/C0CG7L2MYPL/p179623290")
	testing.expect_value(t, p1, "Slack thread follow-up")

	p2 := clean_provisional_title("Check our zotero sync architecture\nhttps://github.com/zotero/zotero")
	testing.expect_value(t, p2, "Check our zotero sync architecture")

	// LLM generated title sanitizer strips quotes, markdown, trailing punctuation, and extra lines
	g1, ok1 := sanitize_generated_title("**\"Slash Menu and Title Paste.\"**\nExtra explanation")
	testing.expect(t, ok1, "valid LLM title")
	testing.expect_value(t, g1, "Slash Menu and Title Paste")

	// An answer instead of a title is rejected, never cut to 64 bytes.
	_, ok2 := sanitize_generated_title(`Cimputer use, the "computer use" tool, is the feature for controlling a desktop`)
	testing.expect(t, !ok2, "an answer is not a title")
	_, ok3 := sanitize_generated_title("I don't have a computer use tool in this session right now")
	testing.expect(t, !ok3, "a reply sentence is not a title")
	g4, ok4 := sanitize_generated_title("Computer Use: Open New Browser Tab\n")
	testing.expect(t, ok4)
	testing.expect_value(t, g4, "Computer Use: Open New Browser Tab")
}

@(test)
test_claude_multistep_formatting_and_legacy_repair :: proc(t: ^testing.T) {
	// 1. Live multi-step Claude stream: paragraph breaks during streaming + narration archived in steps + clean final result!
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)

	th := Store_Thread{id = strings.clone("t-cl"), model_id = strings.clone("claude-opus-5-5")}
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("fix bugs")})
	append(&th.messages, Store_Message{from_user = false, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("")})
	append(&d.state.threads, th)

	job := Daemon_Job{thread_id = "t-cl", msg_idx = 1, provider = .Claude, stdout_fd = -1, stderr_fd = -1}
	daemon_process_job_line(&d, &job, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}`)
	daemon_process_job_line(&d, &job, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Now tracing the code."}}}`)
	daemon_process_job_line(&d, &job, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"tu-1","name":"Bash"}}}`)
	daemon_process_job_line(&d, &job, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":{"description":"Run dev tests","command":"pnpm test"}}]}}`)
	daemon_process_job_line(&d, &job, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}`)
	daemon_process_job_line(&d, &job, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Still tracing the sidebar."}}}`)

	msg := &d.state.threads[0].messages[1]
	// Pre-tool narration was folded into steps and cleared from body; only the current post-tool narration is in msg.text!
	testing.expect_value(t, msg.text, "Still tracing the sidebar.")
	testing.expect(t, len(msg.steps) >= 2, "intermediate narration and tool step must be recorded")
	testing.expect_value(t, msg.steps[0], "Now tracing the code.")
	testing.expect_value(t, msg.steps[1], "Run dev tests")

	// Final result event replaces ephemeral multi-step stream with crisp final answer + duration!
	daemon_process_job_line(&d, &job, `{"type":"result","is_error":false,"duration_ms":610000,"result":"I fixed both bugs in PR #13767.\n\n- First fix\n- Second fix"}`)
	testing.expect_value(t, msg.text, "I fixed both bugs in PR #13767.\n\n- First fix\n- Second fix")
	testing.expect_value(t, job.duration_ms, i64(610000))

	// 2. Legacy glued Claude message repair (never touches inline code or URLs!)
	glued := "Reading both reports. Now tracing the code.Still tracing: checking `div.flex-1.overflow-y-auto` now.Starting dev server at https://github.com/anaralabs/anara/pull/13767 next.Committing against `alpha-ux`.I fixed both bugs."
	fixed, changed := repair_glued_claude_text(glued, context.temp_allocator)
	testing.expect(t, changed, "glued legacy message must be repaired")
	testing.expect(t, strings.contains(fixed, "code.\n\nStill tracing"), "glued .Still must break into paragraph")
	testing.expect(t, strings.contains(fixed, "now.\n\nStarting dev"), "glued .Starting must break into paragraph")
	testing.expect(t, strings.contains(fixed, "`alpha-ux`.\n\nI fixed"), "glued backtick-period-I must break into paragraph")
	testing.expect(t, strings.contains(fixed, "`div.flex-1.overflow-y-auto`"), "inline code must stay intact")
	testing.expect(t, strings.contains(fixed, "https://github.com/anaralabs/anara/pull/13767"), "URL must stay intact")
}

@(test)
test_mention_cache_efficient_delta_context :: proc(t: ^testing.T) {
	parent := Store_Thread{
		id       = strings.clone("t-parent"),
		model_id = strings.clone("claude-opus-5-5"),
	}
	defer store_thread_destroy(&parent)

	append(&parent.messages, Store_Message{from_user = true, text = strings.clone("Fix the scrollbar gutter bug in Sidebar.tsx")})
	append(&parent.messages, Store_Message{from_user = false, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("I removed scrollbar-gutter: stable so the sidebar hides scrollbars cleanly.")})

	// Turn 1: child has synced_count == 0 -> receives bounded parent context so "do this" works!
	p1, s1 := build_mention_context_prompt(&parent, "t-haiku", 0, "@Haiku verify this on Safari", context.temp_allocator)
	testing.expect_value(t, s1, 2)
	testing.expect(t, strings.contains(p1, "Shared conversation context from parent thread"), "Turn 1 injects initial parent context")
	testing.expect(t, strings.contains(p1, "scrollbar-gutter: stable"), "Turn 1 includes Opus's reply")
	testing.expect(t, strings.contains(p1, "@Haiku verify this on Safari"), "Turn 1 includes task")

	// Append user tag + Haiku's mirrored reply (both belong to child_thread_id == "t-haiku")
	append(&parent.messages, Store_Message{
		from_user = true,
		text      = strings.clone("@Haiku verify this on Safari"),
		mention   = Message_Mention_Info{child_thread_id = strings.clone("t-haiku"), is_cross_agent = true},
	})
	append(&parent.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-haiku-5-5"),
		text      = strings.clone("Looks clean on Safari!"),
		mention   = Message_Mention_Info{child_thread_id = strings.clone("t-haiku"), is_cross_agent = true},
	})

	// Turn 2: no new non-child parent messages -> returns raw prompt UNCHANGED (0 bytes overhead, preserves --resume cache!)
	p2, s2 := build_mention_context_prompt(&parent, "t-haiku", 2, "@Haiku also check Firefox", context.temp_allocator)
	testing.expect_value(t, s2, 4)
	testing.expect_value(t, p2, "@Haiku also check Firefox")

	// Turn 3: user chats with Opus on parent, then tags Haiku -> sends ONLY the new delta!
	append(&parent.messages, Store_Message{from_user = true, text = strings.clone("Wait, what about Windows scrollbars?")})
	append(&parent.messages, Store_Message{from_user = false, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Windows uses classic 15px scrollbars.")})

	p3, s3 := build_mention_context_prompt(&parent, "t-haiku", 4, "@Haiku handle that too", context.temp_allocator)
	testing.expect_value(t, s3, 6)
	testing.expect(t, strings.contains(p3, "New parent conversation updates since your last turn"), "Turn 3 sends incremental delta")
	testing.expect(t, strings.contains(p3, "Windows uses classic 15px scrollbars"), "Turn 3 includes new parent turn")
	testing.expect(t, !strings.contains(p3, "scrollbar-gutter: stable"), "Turn 3 does NOT resend old Turn 1 messages")
	testing.expect(t, !strings.contains(p3, "Looks clean on Safari"), "Turn 3 never echoes child's own reply")
}

@(test)
test_daemon_queue_steer_and_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}

	// Create a running thread
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-qtest"),
		title    = strings.clone("Queue Test"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
		running  = true,
	})
	append(&d.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("First")})
	append(&d.state.threads[0].messages, Store_Message{from_user = false, text = strings.clone("")})
	append(&d.jobs, Daemon_Job{
		thread_id = strings.clone("t-qtest"),
		msg_idx   = 1,
		pid       = 0,
		stdout_fd = -1,
		stderr_fd = -1,
	})

	// 1. Default followup_mode == 0 (Queue): sending while running enqueues FIFO without interrupting!
	testing.expect_value(t, d.state.prefs.followup_mode, Followup_Mode.Queue)
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-qtest","group_idx":0,"model_id":"claude-haiku-4-5","prompt":"Second queued","cwd":""}`)
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-qtest","group_idx":0,"model_id":"claude-haiku-4-5","prompt":"Third queued","cwd":""}`)
	testing.expect_value(t, len(d.state.threads[0].queued), 2)
	testing.expect_value(t, d.state.threads[0].queued[0].prompt, "Second queued")
	testing.expect_value(t, d.state.threads[0].queued[1].prompt, "Third queued")
	testing.expect_value(t, len(d.jobs), 1)

	// 2. Queued messages + followup_mode survive JSON serialization roundtrip!
	d.state.prefs.followup_mode = .Steer
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	store_state_write_json(&sb, &d.state, true)
	st2: Store_State
	store_state_init(&st2)
	defer store_state_destroy(&st2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &st2), "state with queued messages parses")
	testing.expect_value(t, st2.prefs.followup_mode, Followup_Mode.Steer)
	testing.expect_value(t, len(st2.threads[0].queued), 2)
	testing.expect_value(t, st2.threads[0].queued[0].prompt, "Second queued")
	testing.expect_value(t, st2.threads[0].queued[1].prompt, "Third queued")

	// 3. remove_queued deletes exact item cleanly
	q2_id := strings.clone(d.state.threads[0].queued[1].id, context.temp_allocator)
	rem_line := strings.concatenate({`{"op":"remove_queued","thread_id":"t-qtest","queue_id":"`, q2_id, `"}`}, context.temp_allocator)
	daemon_handle_client_line(&d, -1, rem_line)
	testing.expect_value(t, len(d.state.threads[0].queued), 1)
	testing.expect_value(t, d.state.threads[0].queued[0].prompt, "Second queued")

	// 4. Stopping by user returns empty drain_tid (preserves queued messages safely in tray!)
	d.jobs[0].stopped_by_user = true
	drain_stopped := daemon_finish_job(&d, &d.jobs[0])
	testing.expect_value(t, drain_stopped, "")
	testing.expect_value(t, len(d.state.threads[0].queued), 1)

	// 5. Natural completion returns thread_id so loop auto-drains next queued message!
	d.jobs[0].stopped_by_user = false
	d.state.threads[0].running = true
	drain_ok := daemon_finish_job(&d, &d.jobs[0])
	testing.expect_value(t, drain_ok, "t-qtest")

	// 6. Superseding active job for Steer removes old job immediately and marks empty assistant text "(Steered)"
	delete(d.state.threads[0].messages[1].text)
	d.state.threads[0].messages[1].text = ""
	sup := daemon_supersede_active_job(&d, "t-qtest")
	testing.expect(t, sup, "supersede removes active job")
	testing.expect_value(t, len(d.jobs), 0)
	testing.expect_value(t, d.state.threads[0].messages[1].text, "(Steered)")
}

@(test)
test_import_onboarding_merges_groups_by_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	defer {
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/w/anara")})
	append(&d.state.groups, Store_Group{name = strings.clone("surface"), path = strings.clone("/w/surface")})
	append(&d.state.threads, Store_Thread{
		id = strings.clone("t-s"), title = strings.clone("Surface work"), model_id = strings.clone(DEFAULT_MODEL_ID), group_idx = 1,
	})

	// Re-running onboarding with a different project order must not re-home existing threads.
	daemon_handle_client_line(&d, -1, `{"op":"import_onboarding","prefs":{},"groups":[{"name":"new","path":"/w/new"},{"name":"surface","path":"/w/surface/"}],"threads":[]}`)

	testing.expect_value(t, len(d.state.groups), 3)
	testing.expect_value(t, d.state.groups[1].path, "/w/surface")
	testing.expect_value(t, d.state.groups[2].path, "/w/new")
	testing.expect_value(t, d.state.threads[0].group_idx, 1)
	testing.expect_value(t, len(d.state.threads), 1)
	testing.expect(t, d.state.prefs.onboarding_completed, "import marks onboarding completed")
}
