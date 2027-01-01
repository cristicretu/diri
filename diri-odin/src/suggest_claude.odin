package diri

import "core:fmt"
import "core:strings"

// The suggested next message after a Claude reply (prompt_suggestion.odin shows it). Claude Code can
// suggest one itself, but only on the chat's own model and by reading the whole chat again. This asks
// Sonnet, in a process of its own, and gives it only the end of the chat: a tenth of the price or
// less, and the same for a long chat as for a short one (docs/bench.md, "What a suggested next
// message costs"). Haiku is cheaper still, but made things up and sometimes sent its reasoning.

SUGGEST_MODEL :: "sonnet"
SUGGEST_WAIT_MS :: i64(20_000)
SUGGEST_REPLY_BYTES :: 4000 // the end of the last reply: what it offers or asks
SUGGEST_OLD_BYTES :: 500
SUGGEST_USER_BYTES :: 700
SUGGEST_USER_COUNT :: 4 // the last messages of theirs: how they write, what they are after

SUGGEST_SYSTEM :: `You predict the next message a person will type to their coding agent.
Reply with only that message, as they would type it: their language, tone and spelling, usually 2 to 10 words, never over 20.
Only suggest a step that follows directly from the agent's last reply: accepting what it offers, answering its question, or the obvious next action such as testing, committing or merging. Never invent a new request, complaint or fact.
If nothing follows directly, reply with exactly NONE.`

Suggest_Job :: struct {
	thread_id:    string,
	msg_idx:      int, // the reply it follows
	pid:          i32,
	stdout_fd:    i32,
	stderr_fd:    i32,
	out_buf:      [dynamic]u8,
	since_ms:     i64,
	refresh_lock: Claude_Refresh_Lock, // claude_refresh_lock.odin
}

@(thread_local)
g_suggest_test_bin: string // tests: a stand-in for the CLI; without one no test starts any

// The end of the chat, as Sonnet reads it. "" = there is no reply to follow.
suggest_claude_prompt :: proc(th: ^Store_Thread, allocator := context.temp_allocator) -> string {
	tail :: proc(s: string, n: int) -> string {
		if len(s) <= n do return s
		i := len(s) - n
		for i < len(s) && s[i] & 0xC0 == 0x80 do i += 1
		return s[i:]
	}
	say :: proc(sb: ^strings.Builder, m: ^Store_Message, reply_bytes: int) {
		who, text := "agent", tail(strings.trim_space(m.text), reply_bytes)
		if m.from_user {
			who = "person"
			text = clip_utf8(strings.trim_space(prompt_strip_context(prompt_strip_pasted(prompt_strip_secrets(prompt_strip_side(m.text))))), SUGGEST_USER_BYTES)
		}
		if len(text) > 0 do fmt.sbprintf(sb, "<%s>\n%s\n</%s>\n", who, text, who)
	}
	last := len(th.messages) - 1
	if last < 0 || th.messages[last].from_user || len(strings.trim_space(th.messages[last].text)) == 0 do return ""
	from, users := last, 0
	for i := last - 1; i >= 0 && users < SUGGEST_USER_COUNT; i -= 1 do if th.messages[i].from_user {
		from = i
		users += 1
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "The end of the chat:\n\n")
	for i in 0 ..< from do if th.messages[i].from_user { // what the chat is about
		say(&sb, &th.messages[i], 0)
		strings.write_string(&sb, "[…]\n")
		break
	}
	for i in from ..= last do say(&sb, &th.messages[i], i == last ? SUGGEST_REPLY_BYTES : SUGGEST_OLD_BYTES)
	strings.write_string(&sb, "\nWrite the person's next message.")
	return strings.to_string(sb)
}

// Only words come back, so nothing of a coding session is loaded: no tools, MCP servers, hooks,
// skills or CLAUDE.md. Nothing reads this prompt twice, so it isn't written to the cache, which costs more.
suggest_claude_argv :: proc(space: string) -> [dynamic]cstring {
	argv := make([dynamic]cstring, 0, 32, context.temp_allocator)
	append(&argv,
		cstring("claude"), cstring("-p"),
		cstring("--model"), cstring(SUGGEST_MODEL), cstring("--effort"), cstring("low"),
		cstring("--no-session-persistence"),
		cstring("--tools"), cstring(""), cstring("--strict-mcp-config"), cstring("--disable-slash-commands"),
		cstring("--settings"), cstring(`{"disableAllHooks":true}`),
		cstring("--system-prompt"), cstring(SUGGEST_SYSTEM),
		cstring("--output-format"), cstring("text"), nil,
	)
	ask_apply_bin_override(.Claude, argv)
	_ = accounts_apply_argv(&g_accounts, .Claude, &argv, space) // the account the chat is on
	if !ODIN_TEST && len(g_ask_agent_bin_override[.Claude]) == 0 && !agent_defaults_apply_argv(.Claude, &argv, context.temp_allocator) {
		_ = cli_resolve_local_argv(&argv, "claude", context.temp_allocator)
	}
	when ODIN_TEST { argv[0] = strings.clone_to_cstring(g_suggest_test_bin, context.temp_allocator) }
	if string(argv[0]) != "/usr/bin/env" do inject_at(&argv, 0, cstring("/usr/bin/env"))
	inject_at(&argv, 1, cstring("CLAUDE_CODE_DISABLE_CLAUDE_MDS=1"), cstring("DISABLE_PROMPT_CACHING=1"))
	return argv
}

// Claude's reply is finished and the apps know: ask what they might send next.
suggest_claude_start :: proc(d: ^Daemon, job: ^Daemon_Job) {
	when ODIN_TEST { if len(g_suggest_test_bin) == 0 do return }
	if job.provider != .Claude || job.stopped_by_user || job.failed || job.exit_code != 0 || job.limit.hit || live_unread(job) > 0 do return
	i := store_find_thread(&d.state, job.thread_id)
	if i < 0 do return
	th := &d.state.threads[i]
	if !prompt_suggestion_fits(d, th, .Claude, job.msg_idx) do return
	prompt := suggest_claude_prompt(th)
	if len(prompt) == 0 do return
	suggest_claude_cancel(d, th.id)
	agent_defaults_reload()
	argv := suggest_claude_argv(daemon_thread_space(d, th))
	cwd_str := diri_ensure_data_dir()
	rlock, cfg_dir, is_def, acc_key, wait := claude_refresh_gate_try_start(d, argv[:])
	if wait {
		claude_refresh_gate_enqueue_suggest(d, acc_key, cfg_dir, is_def, th.id, job.msg_idx, prompt, cwd_str, argv[:])
		return
	}
	pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
	cwd := strings.clone_to_cstring(cwd_str, context.temp_allocator)
	if diri_proc_spawn_argv_stdin(raw_data(argv), cwd, &pid, &in_fd, &out_fd, &err_fd) != 0 {
		claude_refresh_lock_release(&rlock)
		return
	}
	_ = daemon_job_send_line(in_fd, prompt) // on stdin: a chat's words stay out of the process list
	daemon_job_close_stdin(in_fd)
	append(&d.suggest_jobs, Suggest_Job{
		thread_id    = strings.clone(th.id), msg_idx = job.msg_idx,
		pid          = pid, stdout_fd = out_fd, stderr_fd = err_fd, since_ms = live_now_ms(),
		refresh_lock = rlock,
	})
}

@(private = "file")
suggest_job_end :: proc(d: ^Daemon, i: int) {
	s := &d.suggest_jobs[i]
	if s.pid > 0 {
		if !claude_refresh_defer_kill(d, s.pid, s.refresh_lock.config_dir) {
			diri_proc_kill_group(s.pid)
			append(&d.reap_pids, s.pid)
		}
	}
	claude_refresh_lock_release(&s.refresh_lock)
	if s.stdout_fd >= 0 do diri_fd_close(s.stdout_fd)
	if s.stderr_fd >= 0 do diri_fd_close(s.stderr_fd)
	delete(s.thread_id)
	delete(s.out_buf)
	ordered_remove(&d.suggest_jobs, i)
}

// Stops what is being asked for one chat, or for all ("").
suggest_claude_cancel :: proc(d: ^Daemon, thread_id := "") {
	claude_refresh_gate_cancel_pending_suggest(d, thread_id)
	#reverse for &s, i in d.suggest_jobs do if len(thread_id) == 0 || s.thread_id == thread_id do suggest_job_end(d, i)
}

suggest_claude_drop :: proc(d: ^Daemon) {
	suggest_claude_cancel(d)
	delete(d.suggest_jobs)
	d.suggest_jobs = nil
}

// What it answered, or "" for nothing to suggest.
suggest_claude_text :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) >= 2 && s[0] == '"' && s[len(s) - 1] == '"' do s = s[1:len(s) - 1]
	if strings.equal_fold(strings.trim_right(s, "."), "none") do return ""
	return prompt_suggestion_text(s)
}

// Daemon loop.
suggest_claude_tick :: proc(d: ^Daemon) {
	buf: [1024]u8
	for i := 0; i < len(d.suggest_jobs); {
		s := &d.suggest_jobs[i]
		for fd in ([?]^i32{&s.stdout_fd, &s.stderr_fd}) {
			for fd^ >= 0 {
				n := diri_fd_read_nonblock(fd^, raw_data(buf[:]), i32(len(buf)))
				if n == 0 do break
				if n < 0 {
					diri_fd_close(fd^)
					fd^ = -1
				} else if fd == &s.stdout_fd && len(s.out_buf) < 4096 {
					claude_refresh_lock_on_progress(&s.refresh_lock)
					append(&s.out_buf, ..buf[:n])
				}
			}
		}
		ti := store_find_thread(&d.state, s.thread_id)
		// They sent something, or it was switched off: nobody is waiting for it any more.
		gone := ti < 0 || !prompt_suggestion_fits(d, &d.state.threads[ti], .Claude, s.msg_idx) || live_now_ms() - s.since_ms > SUGGEST_WAIT_MS
		code: i32 = 0
		if !gone && (s.stdout_fd >= 0 || diri_proc_wait_nonblock(s.pid, &code) == 0) {
			i += 1
			continue
		}
		if !gone {
			s.pid = -1 // reaped
			if code == 0 do prompt_suggestion_send(d, s.thread_id, s.msg_idx, suggest_claude_text(string(s.out_buf[:])))
		}
		suggest_job_end(d, i)
	}
}
