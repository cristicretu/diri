package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import "../sysport/posix"

// Native forks (thread_branch.odin) and side chat (side_chat.odin, side_chat_daemon.odin).

@(private = "file")
sct_thread :: proc(id, sid: string) -> Store_Thread {
	th := Store_Thread{id = strings.clone(id), title = strings.clone("Parser"), cwd = strings.clone("/tmp/x"), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone(sid), last_provider = .Claude, group_idx = 0, named = true}
	for s, i in ([4]string{"first prompt", "first reply", "second prompt", "second reply"}) {
		append(&th.messages, Store_Message{from_user = i % 2 == 0, text = strings.clone(s), model_id = strings.clone("claude-opus-5-5")})
	}
	return th
}

@(private = "file")
sct_argv :: proc(argv: []cstring) -> string {
	parts := make([dynamic]string, 0, len(argv), context.temp_allocator)
	for a in argv do if a != nil do append(&parts, string(a))
	return strings.join(parts[:], " ", context.temp_allocator)
}

@(test)
test_fork_native_first_turn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := sct_thread("t-1", "sess-parent")
	defer store_thread_destroy(&src)
	f := store_thread_branch_clone(&src, 4, "t-2", "Parser (fork)")
	defer store_thread_destroy(&f)
	testing.expect_value(t, f.claude_sid, "") // never the parent's, so nothing writes there
	testing.expect_value(t, f.fork_from_sid, "sess-parent")

	// It goes on in the style its parent's session began with, whatever Settings say now.
	f.claude_style = strings.clone("Concise")
	claude_session_begin(&f)
	testing.expect_value(t, f.claude_style, "Concise")
	// The first turn resumes the parent's conversation into a new one, with only the new words.
	testing.expect_value(t, build_effective_prompt(&f, .Claude, "next", context.temp_allocator), "next")
	sid, fork := thread_resume_sid(&f, .Claude)
	spec := model_spec_by_id("claude-opus-5-5")
	line := sct_argv(build_provider_argv(spec, sid, "next", context.temp_allocator, fork = fork)[:])
	testing.expect(t, strings.contains(line, "--resume sess-parent --fork-session"), line)
	// Another agent gets the history as text.
	testing.expect(t, strings.contains(build_effective_prompt(&f, .Codex, "next", context.temp_allocator), "second reply"))
	_, fork = thread_resume_sid(&f, .Codex)
	testing.expect(t, !fork)

	// Only an answer under a new id makes that conversation the fork's own.
	testing.expect(t, !fork_takes_sid(&f, .Claude, &Stream_Event{session_id = "sess-new"}), "not at init")
	testing.expect(t, !fork_takes_sid(&f, .Claude, &Stream_Event{session_id = "sess-new", is_done = true, error_text = "No conversation found"}), "not when it failed")
	testing.expect(t, !fork_takes_sid(&f, .Claude, &Stream_Event{session_id = "sess-parent", text_delta = "a"}), "never the parent's")
	testing.expect_value(t, f.fork_from_sid, "sess-parent")

	// A fork of a fork that has not run yet branches off the same conversation.
	g := store_thread_branch_clone(&f, 4, "t-3", "Parser (fork)")
	defer store_thread_destroy(&g)
	testing.expect_value(t, g.fork_from_sid, "sess-parent")

	testing.expect(t, fork_takes_sid(&f, .Claude, &Stream_Event{session_id = "sess-new", text_delta = "a"}))
	testing.expect_value(t, f.fork_from_sid, "")
	thread_set_provider_sid(&f, .Claude, "sess-new")
	sid, fork = thread_resume_sid(&f, .Claude)
	testing.expect(t, sid == "sess-new" && !fork, "later turns resume the fork itself")

	fork_parent_gone(&g, "Error: rate limited")
	testing.expect_value(t, g.fork_from_sid, "sess-parent")
	fork_parent_gone(&g, "No conversation found with session ID: sess-parent")
	testing.expect_value(t, g.fork_from_sid, "")
}

@(test)
test_fork_falls_back_to_handoff :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	none :: proc(t: ^testing.T, src: ^Store_Thread, keep: int, why: string) {
		f := store_thread_branch_clone(src, keep, "t-2", "x")
		defer store_thread_destroy(&f)
		testing.expect_value(t, f.fork_from_sid, "")
		testing.expect(t, strings.contains(build_effective_prompt(&f, .Claude, "next", context.temp_allocator), "first reply"), why)
	}
	src := sct_thread("t-1", "sess-parent")
	defer store_thread_destroy(&src)
	none(t, &src, 2, "a cut in the middle")
	none(t, &src, 3, "a cut at a prompt")
	src.running = true
	none(t, &src, 4, "a turn still running")
	src.running = false
	src.last_provider = .Codex
	none(t, &src, 4, "another agent answered last")
	src.last_provider = .Claude
	src.host = strings.clone("box")
	none(t, &src, 4, "a chat on another machine")
	delete(src.host)
	src.host = ""

	// The parent's next turn would be in the branch too; rewinding the branch cuts it.
	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, store_thread_branch_clone(&src, 4, "t-2", "x"), store_thread_branch_clone(&src, 4, "t-3", "x"))
	fork_parent_moves_on(&d, "")
	fork_parent_moves_on(&d, "sess-other")
	testing.expect_value(t, d.state.threads[0].fork_from_sid, "sess-parent")
	store_thread_rewind(&d.state.threads[1], 2)
	testing.expect_value(t, d.state.threads[1].fork_from_sid, "")
	fork_parent_moves_on(&d, "sess-parent")
	testing.expect_value(t, d.state.threads[0].fork_from_sid, "")
}

@(test)
test_fork_from_sid_is_stored :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, derr := os.make_directory_temp("", "diri-fork-*", context.allocator)
	if !testing.expect(t, derr == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.tprintf("%s/state.json", dir)
	src := sct_thread("t-1", "sess-parent")
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.threads, store_thread_branch_clone(&src, 4, "t-2", "x"), src)
	if !testing.expect(t, store_state_save_atomic(path, &s)) do return
	raw, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, strings.count(string(raw), "fork_from_sid"), 1) // absent where unused
	back: Store_State
	defer store_state_destroy(&back)
	if !testing.expect(t, store_state_load(path, &back)) do return
	testing.expect_value(t, back.threads[0].fork_from_sid, "sess-parent")
	testing.expect_value(t, back.threads[0].claude_sid, "")
	testing.expect_value(t, back.threads[1].fork_from_sid, "")
}

@(test)
test_side_btw_and_question :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	q, ok := side_btw_question("/btw why a scan?")
	testing.expect(t, ok && q == "why a scan?")
	q, ok = side_btw_question("  /btw\nwhy\n")
	testing.expect(t, ok && q == "why")
	q, ok = side_btw_question("/btw")
	testing.expect(t, ok && q == "")
	_, ok = side_btw_question("/btween")
	testing.expect(t, !ok)
	_, ok = side_btw_question("see /btw")
	testing.expect(t, !ok)

	testing.expect_value(t, side_question_text("", "why?"), "why?")
	testing.expect_value(t, side_question_text("a\nb", "why?"), "About this part of the conversation:\n\n> a\n> b\n\nwhy?")
	long := side_question_text(strings.repeat("x", 9000, context.temp_allocator), "why?")
	testing.expect(t, len(long) < 6200 && strings.contains(long, "> […]\n"), "a long quote is cut")
}

@(test)
test_side_available :: proc(t: ^testing.T) {
	th := sct_thread("t-1", "sess-1")
	defer store_thread_destroy(&th)
	testing.expect(t, side_chat_available(&th))
	testing.expect(t, !side_chat_available(nil))
	th.last_provider = .Codex
	testing.expect(t, !side_chat_available(&th), "Claude has not seen the last answers")
	th.last_provider = .Claude
	th.host = strings.clone("box")
	testing.expect(t, !side_chat_available(&th))
	delete(th.host)
	th.host = ""
	delete(th.claude_sid)
	th.claude_sid = ""
	testing.expect(t, !side_chat_available(&th), "nothing to ask about yet")
	th.running = true
	testing.expect(t, side_chat_available(&th))
}

// ── A stand-in claude ────────────────────────────────────────────────────────

// Answers a side question at once, also while a turn streams; "wait" streams for a long time.
// Every start's arguments are added to argv.log beside it.
@(private = "file")
SIDE_AGENT :: `import json, os, queue, sys, threading, time
here = os.path.dirname(os.path.abspath(__file__))
a = sys.argv[1:]
open(os.path.join(here, "argv.log"), "a").write(" ".join(a) + "\n")
sid = "sess-new" if "--fork-session" in a or "--resume" not in a else a[a.index("--resume") + 1]
def out(**o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
if "sess-gone" in a:
    sys.stderr.write("No conversation found with session ID: sess-gone\n"); sys.stderr.flush()
    out(type="result", subtype="error_during_execution", is_error=True, session_id="sess-throwaway", errors=["No conversation found with session ID: sess-gone"])
    sys.exit(1)
q = queue.Queue()
def side(m):
    r = m["request"]; words = r["question"]
    if words == "old": return out(type="control_response", response={"subtype": "error", "request_id": m["request_id"], "error": "Unsupported control request subtype: side_question"})
    if words == "empty": return out(type="control_response", response={"subtype": "success", "request_id": m["request_id"], "response": {"response": "(no answer)", "synthetic": True}})
    out(type="control_response", response={"subtype": "success", "request_id": m["request_id"], "response": {"response": "side:%s:%d" % (words, len(r["history"])), "synthetic": False}})
def rd():
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "control_request":
            if m["request"].get("subtype") == "side_question": side(m)
            else: out(type="control_response", response={"subtype": "success", "request_id": m["request_id"], "response": {}})
        elif m.get("type") == "user": q.put(m)
    q.put(None)
threading.Thread(target=rd, daemon=True).start()
def delta(t): out(type="stream_event", event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}, session_id=sid, parent_tool_use_id=None)
while True:
    m = q.get()
    if m is None: break
    out(type="system", subtype="init", session_id=sid)
    out(**{**m, "isReplay": True})
    words = m["message"]["content"][0]["text"]
    for i in range(400 if words == "wait" else 1):
        delta("w%d " % i); time.sleep(0.02)
    out(type="result", subtype="success", is_error=False, result="", session_id=sid)
`

@(private = "file")
Side_Rig :: struct {
	d:    Daemon,
	dir:  string,
	home: string,
	fds:  [2]posix.FD,
}

@(private = "file")
rig_open :: proc(r: ^Side_Rig) -> bool {
	python := workspace_find_bin("python" when ODIN_OS == .Windows else "python3")
	if len(python) == 0 {
		log.warn("no Python on PATH: the stand-in agent can't run")
		return false
	}
	dir, derr := os.make_directory_temp("", "diri-side-*", context.allocator)
	if derr != nil do return false
	r.dir = dir
	r.home = test_home_save()
	os.set_env("HOME", dir)
	py := fmt.tprintf("%s/claude.py", dir)
	_ = os.write_entire_file(py, transmute([]u8)string(SIDE_AGENT))
	when ODIN_OS == .Windows {
		script := fmt.tprintf("%s/claude.cmd", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("@\"%s\" \"%s\" %%*\r\n", python, py))
	} else {
		script := fmt.tprintf("%s/claude", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\nexec \"%s\" \"%s\" \"$@\"\n", python, py))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	g_ask_agent_bin_override[.Claude] = strings.clone(script)
	d := &r.d
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/state.json", dir)
	store_state_init(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(dir)})
	th := sct_thread("t-1", "sess-parent")
	delete(th.cwd)
	th.cwd = strings.clone(dir)
	append(&d.state.threads, th)
	posix.pipe(&r.fds) // an app that hears what the daemon says
	diri_fd_set_blocking(i32(r.fds[0]), 0)
	append(&d.clients, Daemon_Client_Conn{fd = i32(r.fds[1]), is_app = true})
	return true
}

@(private = "file")
rig_close :: proc(r: ^Side_Rig) {
	d := &r.d
	side_daemon_drop(d)
	for &j in d.jobs {
		if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
		daemon_job_destroy(&j)
	}
	delete(d.jobs)
	delete(d.reap_pids); delete(d.reap_hard)
	for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
	delete(d.title_jobs)
	delete(d.clients)
	posix.close(r.fds[0])
	posix.close(r.fds[1])
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(g_ask_agent_bin_override[.Claude])
	g_ask_agent_bin_override[.Claude] = ""
	test_home_restore(r.home)
	os.remove_all(r.dir)
	delete(r.dir)
}

@(private = "file")
rig_until :: proc(r: ^Side_Rig, cond: proc(d: ^Daemon) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 10_000 {
		daemon_poll_jobs(&r.d)
		side_daemon_tick(&r.d)
		if cond(&r.d) do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// Asks, waits, and returns the line the app is sent.
@(private = "file")
rig_ask :: proc(t: ^testing.T, r: ^Side_Rig, id, question: string, history := "[]") -> string {
	_ = ac_drain(i32(r.fds[0]))
	daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"side_ask","thread_id":"t-1","ask_id":"%s","question":"%s","history":%s}}`, id, question, history))
	testing.expect(t, rig_until(r, proc(d: ^Daemon) -> bool {return len(d.side_asks) == 0}), "answered")
	for line in strings.split_lines(ac_drain(i32(r.fds[0])), context.temp_allocator) do if strings.contains(line, `"side_answer"`) do return line
	return ""
}

@(private = "file")
rig_argv :: proc(r: ^Side_Rig) -> []string {
	raw, _ := os.read_entire_file(fmt.tprintf("%s/argv.log", r.dir), context.temp_allocator)
	return strings.split_lines(strings.trim_space(string(raw)), context.temp_allocator)
}

@(test)
test_side_ask_real_process :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // HOME and the agent override are app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Side_Rig)
	defer free(r)
	if !rig_open(r) do return
	defer rig_close(r)
	d := &r.d

	// Nothing running: a process of its own reads the session and leaves it as it was.
	testing.expect_value(t, rig_ask(t, r, "a1", "why?", `[{"question":"x","response":"y"}]`), `{"ev":"side_answer","thread_id":"t-1","ask_id":"a1","text":"side:why?:1"}`)
	args := rig_argv(r)
	testing.expect_value(t, len(args), 1)
	testing.expect(t, strings.contains(args[0], "--resume sess-parent") && strings.contains(args[0], "--no-session-persistence"), args[0])
	testing.expect(t, len(d.jobs) == 0 && !d.state.threads[0].running && len(d.state.threads[0].messages) == 4, "no turn ran")
	testing.expect_value(t, d.state.threads[0].claude_sid, "sess-parent")

	testing.expect(t, strings.contains(rig_ask(t, r, "a2", "empty"), "Claude couldn't answer."))
	testing.expect(t, strings.contains(rig_ask(t, r, "a3", "old"), SIDE_ASK_OLD))
	started := len(rig_argv(r))

	// While a turn runs, its own process answers and the turn goes on.
	testing.expect_value(t, daemon_submit(d, 0, model_spec_by_id("claude-opus-5-5"), "wait", r.dir, nil), Send_Choice.Start)
	if !testing.expect(t, rig_until(r, proc(d: ^Daemon) -> bool {return len(d.jobs) == 1 && strings.contains(d.state.threads[0].messages[5].text, "w3 ")}), "streaming") do return
	testing.expect(t, strings.contains(rig_ask(t, r, "a4", "now?"), `"text":"side:now?:0"`))
	testing.expect_value(t, len(rig_argv(r)), started + 1) // the turn's
	th := &d.state.threads[0]
	testing.expect(t, th.running && len(th.messages) == 6, "the turn is untouched")
	testing.expect(t, !strings.contains(th.messages[5].text, "side:"), th.messages[5].text)
	testing.expect(t, !strings.contains(th.messages[5].text, "w399"), "answered before the turn ended")
}

// Codex says something on the way, loses the connection once, then answers; "bad" ends in an error.
@(private = "file")
SIDE_CODEX :: `import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
a = sys.argv[1:]
json.dump(a, open(os.path.join(here, "codex.json"), "w"))
def out(**o): print(json.dumps(o, separators=(",", ":")), flush=True)
def say(t): out(type="item.completed", item={"id": "i", "type": "agent_message", "text": t})
out(type="thread.started", thread_id="cx-side")
say("Let me look.")
out(type="error", message="Reconnecting... 1/5")
if a[-1].endswith("bad"): out(type="turn.failed", error={"message": "You've hit your usage limit."})
else: say("Yes: heron."); out(type="turn.completed", usage={})
`

// Another model than the session's: Claude in a process of its own at that model, others from the
// conversation as text. The session stays as it was.
@(test)
test_side_ask_another_model :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Side_Rig)
	defer free(r)
	if !rig_open(r) do return
	defer rig_close(r)
	d := &r.d
	ask :: proc(t: ^testing.T, r: ^Side_Rig, id, question, model, effort: string) -> string {
		_ = ac_drain(i32(r.fds[0]))
		daemon_handle_client_line(&r.d, -1, fmt.tprintf(`{{"op":"side_ask","thread_id":"t-1","ask_id":"%s","question":"%s","history":[{{"question":"earlier?","response":"no"}}],"model_id":"%s","effort":"%s","speed":""}}`, id, question, model, effort))
		testing.expect(t, rig_until(r, proc(d: ^Daemon) -> bool {return len(d.side_asks) == 0}), "answered")
		for line in strings.split_lines(ac_drain(i32(r.fds[0])), context.temp_allocator) do if strings.contains(line, `"side_answer"`) do return line
		return ""
	}

	// The session's own process answers only as itself.
	testing.expect_value(t, daemon_submit(d, 0, model_spec_by_id("claude-opus-5-5"), "wait", r.dir, nil), Send_Choice.Start)
	if !testing.expect(t, rig_until(r, proc(d: ^Daemon) -> bool {return len(d.jobs) == 1 && strings.contains(d.state.threads[0].messages[5].text, "w3 ")}), "streaming") do return
	n := len(rig_argv(r))
	testing.expect(t, strings.contains(ask(t, r, "b1", "now?", "claude-opus-5-5", ""), `"text":"side:now?:1"`))
	testing.expect_value(t, len(rig_argv(r)), n)
	testing.expect(t, strings.contains(ask(t, r, "b2", "now?", "claude-sonnet-5-5", ""), `"text":"side:now?:1"`))
	args := rig_argv(r)
	if testing.expect_value(t, len(args), n + 1) do testing.expect(t, strings.contains(args[n], "--model claude-sonnet-5-5") && strings.contains(args[n], "--resume sess-parent") && strings.contains(args[n], "--no-session-persistence"), args[n])

	when ODIN_OS != .Windows {
		py := fmt.tprintf("%s/codex.py", r.dir)
		_ = os.write_entire_file(py, transmute([]u8)string(SIDE_CODEX))
		script := fmt.tprintf("%s/codex", r.dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\nexec \"%s\" \"%s\" \"$@\"\n", workspace_find_bin("python3"), py))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
		g_ask_agent_bin_override[.Codex] = strings.clone(script)
		defer {delete(g_ask_agent_bin_override[.Codex]); g_ask_agent_bin_override[.Codex] = ""}
		testing.expect_value(t, ask(t, r, "b3", "which bird?", "gpt-6.3-astra", ""), `{"ev":"side_answer","thread_id":"t-1","ask_id":"b3","text":"Yes: heron."}`)
		raw, _ := os.read_entire_file(fmt.tprintf("%s/codex.json", r.dir), context.temp_allocator)
		got := string(raw)
		for want in ([?]string{`"--ephemeral"`, `sandbox_mode=\"read-only\"`, `"gpt-6.3-astra"`, "User: first prompt", "second reply", "Question: earlier?", "Answer: no", "which bird?"}) do testing.expect(t, strings.contains(got, want), want)
		testing.expect(t, strings.contains(ask(t, r, "b4", "bad", "gpt-6.3-astra", ""), `"error":"You've hit your usage limit."`))
	}
	testing.expect(t, strings.contains(ask(t, r, "b5", "x", "acp:opencode", ""), `"error":"Claude couldn't answer."`))
	th := &d.state.threads[0]
	testing.expect(t, th.running && len(th.messages) == 6 && th.model_id == "claude-opus-5-5" && th.codex_sid == "", "the session is untouched")
}

@(test)
test_fork_native_real_process :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r := new(Side_Rig)
	defer free(r)
	if !rig_open(r) do return
	defer rig_close(r)
	d := &r.d
	f := store_thread_branch_clone(&d.state.threads[0], 4, "t-2", "Parser (fork)")
	f.named = true
	append(&d.state.threads, f)
	spec := model_spec_by_id("claude-opus-5-5")
	done :: proc(d: ^Daemon) -> bool {return !d.state.threads[1].running && len(d.jobs) == 0}

	testing.expect_value(t, daemon_submit(d, 1, spec, "one", r.dir, nil), Send_Choice.Start)
	if !testing.expect(t, rig_until(r, done), "the first turn ended") do return
	args := rig_argv(r)
	testing.expect(t, strings.contains(args[0], "--resume sess-parent --fork-session"), args[0])
	th := &d.state.threads[1]
	testing.expect_value(t, th.claude_sid, "sess-new")
	testing.expect_value(t, th.fork_from_sid, "")
	testing.expect_value(t, d.state.threads[0].claude_sid, "sess-parent")

	testing.expect_value(t, daemon_submit(d, 1, spec, "two", r.dir, nil), Send_Choice.Start)
	if !testing.expect(t, rig_until(r, done), "the second turn ended") do return
	args = rig_argv(r)
	last := args[len(args) - 1]
	testing.expect(t, strings.contains(last, "--resume sess-new") && !strings.contains(last, "--fork-session"), last)

	// The parent's conversation is gone: nothing of the failed branch is kept, so Retry sends the messages.
	delete(th.claude_sid)
	th.claude_sid = ""
	th.fork_from_sid = strings.clone("sess-gone")
	testing.expect_value(t, daemon_submit(d, 1, spec, "three", r.dir, nil), Send_Choice.Start)
	if !testing.expect(t, rig_until(r, done), "the failed turn ended") do return
	th = &d.state.threads[1]
	testing.expect_value(t, th.claude_sid, "")
	testing.expect_value(t, th.fork_from_sid, "")
}

// ── In the app ───────────────────────────────────────────────────────────────

SIDE_PNG_OUT :: #config(SIDE_PNG_OUT, "")

@(private = "file")
SIDE_REPLY :: "The list sorts by `due_date`, which has no index, so Postgres scans the whole table.\n\nI added `invoices_account_due_idx` on `(account_id, due_date)`. On the copy of production data the query went from 840 ms to 6 ms.\n\nThe old `invoices_due_idx` is no longer used by any query."
@(private = "file")
SIDE_ANSWER :: "Every query on that page filters by account first, so `account_id` has to lead:\n\n```sql\nCREATE INDEX invoices_account_due_idx\n  ON invoices (account_id, due_date);\n```\n\nWith `due_date` first, Postgres would still read rows of **every** account in the date range."

@(private = "file")
Shot :: struct {
	w, h: f32,
	qc:   i32,
	bg:   [4]f32,
}

@(private = "file")
side_frames :: proc(s: ^Shot, n: int, events: []Event = nil) {
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	ime: [4]f32
	dark: bool
	for i in 0 ..< n {
		diri_os_headless_frame_tick()
		ev := i == 0 ? events : nil
		_ = app_frame(raw_data(ev), i32(len(ev)), s.w, s.h, 1.0 / 60, quads, qcap, &s.qc, &s.bg, &dark, &ime)
	}
}

@(private = "file")
side_click :: proc(s: ^Shot, r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	evs := [?]Event{{kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}, {kind = .Mouse_Up, x = x, y = y}}
	side_frames(s, 2, evs[:])
}

@(private = "file")
side_type :: proc(s: ^Shot, text: string) {
	for r in text {
		b, n := utf8.encode_rune(r)
		ev := [1]Event{{kind = .Text, text_len = i32(n)}}
		copy(ev[0].text[:], b[:n])
		side_frames(s, 1, ev[:])
	}
}

@(private = "file")
side_key_press :: proc(s: ^Shot, k: Key_Code) {
	ev := [1]Event{{kind = .Key_Down, key = k}}
	side_frames(s, 2, ev[:])
}

@(private = "file")
side_answer :: proc(text: string, err := false) {
	th := side_thread("s-inv")
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"side_answer","thread_id":"s-inv","ask_id":"%s","%s":`, th.items[len(th.items) - 1].id, err ? "error" : "text")
	json_write_str(&b, text)
	strings.write_byte(&b, '}')
	_ = daemon_client_apply_line(&g_app.client, strings.to_string(b))
}

@(private = "file")
side_app_open :: proc(t: ^testing.T, home, theme: string) -> (peer: i32, ok: bool) {
	chats := [?][3]string{{"s-inv", "Index the invoices table", SIDE_REPLY}, {"s-nav", "Fix the mobile menu", "The menu now closes when the route changes, so it is shut on the new page too."}}
	d: Daemon
	store_state_init(&d.state)
	defer {store_state_destroy(&d.state); state_tail_sent_destroy(&d)}
	d.state.prefs.onboarding_completed = true
	append(&d.state.groups, Store_Group{name = strings.clone("billing"), path = strings.clone(home)})
	for c, i in chats {
		th := Store_Thread{id = strings.clone(c[0]), title = strings.clone(c[1]), cwd = strings.clone(home), model_id = strings.clone("claude-opus-5-5"), claude_sid = strings.clone("sess-x"), last_provider = .Claude, updated_at = diri_now_unix() - i64(i) * 900}
		append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone(i == 0 ? "The invoices list is slow for accounts with a lot of rows." : "The menu stays open after tapping a link on a phone.")})
		append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone(c[2])})
		append(&d.state.threads, th)
	}
	side_chat_reset()
	app_init()
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.splits = {}
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	g_app.dark_mode = theme == "dark"
	g_themes.builtin_auto = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-inv"))
	peer = ac_connect(&g_app.client)
	return peer, testing.expect(t, peer >= 0, "socketpair")
}

@(private = "file")
side_app_close :: proc(peer: i32) {
	ac_disconnect(&g_app.client, peer)
	side_chat_reset()
	field_clear(&g_app.composer_field)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.splits = {}
}

@(test)
test_side_chat_through_app_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/side-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless renderer") do return
	peer, ok := side_app_open(t, home, "dark")
	defer side_app_close(peer)
	if !ok do return
	s := Shot{w = 1300, h = 800}
	side_frames(&s, 20)
	_ = ac_drain(peer)

	// "/btw …" from the message box opens the pane and asks; nothing is sent to the session.
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	_ = field_append_text(&g_app.composer_field, "/btw why account first?", true)
	side_key_press(&s, .Enter)
	w := ac_drain(peer)
	testing.expect(t, strings.contains(w, `"op":"side_ask","thread_id":"s-inv"`) && strings.contains(w, `"question":"why account first?"`), w)
	testing.expect(t, !strings.contains(w, `"op":"send"`), w)
	testing.expect_value(t, g_app.composer_field.len, 0)
	testing.expect(t, side_chat_showing() && g_side.docked && g_app.beh.focused_id == ID_SIDE_CHAT)

	// One question at a time: what is typed meanwhile stays in the box.
	side_type(&s, "and then")
	side_key_press(&s, .Enter)
	testing.expect(t, !strings.contains(ac_drain(peer), "side_ask"))
	testing.expect_value(t, field_str(&g_side.field), "and then")
	testing.expect_value(t, g_app.composer_field.len, 0)
	side_answer(SIDE_ANSWER)
	side_frames(&s, 3)
	side_click(&s, g_side.send_r)
	w = ac_drain(peer)
	testing.expect(t, strings.contains(w, `"question":"and then"`) && strings.contains(w, `"history":[{"question":"why account first?","response":"Every query`), w)

	// It failed: Ask again sends the same question.
	side_answer("Claude couldn't answer.", true)
	side_frames(&s, 40)
	if testing.expect(t, g_side.again_r.w > 0) do side_click(&s, g_side.again_r)
	testing.expect(t, strings.contains(ac_drain(peer), `"question":"and then"`))
	side_answer("Yes.")

	// A reply quoted from its menu goes with the question.
	msg_actions_run(&g_app, .Side_Ask, 1)
	side_frames(&s, 3)
	testing.expect_value(t, side_thread("s-inv").quote, SIDE_REPLY)
	side_type(&s, "sure?")
	side_key_press(&s, .Enter)
	testing.expect(t, strings.contains(ac_drain(peer), `"question":"About this part of the conversation:\n\n> The list sorts by`))
	testing.expect_value(t, side_thread("s-inv").quote, "")
	side_answer("Yes.")
	testing.expect_value(t, len(g_app.client.state.threads[store_find_thread(&g_app.client.state, "s-inv")].messages), 2)

	// A half-written question stays with its session.
	side_type(&s, "half")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-nav"))
	side_frames(&s, 3)
	testing.expect(t, !side_chat_showing() && g_app.beh.focused_id != ID_SIDE_CHAT)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-inv"))
	side_frames(&s, 3)
	testing.expect(t, side_chat_showing())
	testing.expect_value(t, field_str(&g_side.field), "half")

	// Esc closes and gives the message box back; so does the cross.
	side_click(&s, g_side.box_r)
	side_key_press(&s, .Escape)
	testing.expect(t, !side_chat_showing() && g_app.beh.focused_id == ID_COMPOSER_INPUT)
	_ = side_chat_open(&g_app, "s-inv")
	side_frames(&s, 2)
	side_click(&s, g_side.close_r)
	testing.expect(t, !side_chat_showing())

	// Clicking the chat's message box types there again, the pane staying open.
	_ = side_chat_open(&g_app, "s-inv")
	side_frames(&s, 2)
	side_click(&s, Rect{560, 725, 20, 10})
	side_type(&s, "z")
	testing.expect_value(t, field_str(&g_app.composer_field), "z")
	testing.expect(t, side_chat_showing())
}

// Models for the picker, like a computer with Claude, Codex, Gemini and OpenCode on it.
@(private = "file")
side_models :: proc() -> (prev: ^Model_Bank) {
	prev = models_bank_published()
	per: [Agent_Provider][dynamic]Model_Entry
	for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 8)
	all := Effort_Set{.Low, .Medium, .High, .XHigh, .Max}
	append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = true, efforts = all, supports = {.Ultracode, .Fast, .Auto}},
		Model_Entry{id = "claude-sonnet-5-5", label = "Claude Sonnet 5.5", provider = .Claude, listed = true, efforts = all},
		Model_Entry{id = "claude-haiku-5-5", label = "Claude Haiku 5.5", provider = .Claude, listed = true})
	append(&per[.Codex], Model_Entry{id = "gpt-6.3-astra", label = "GPT-6.3 Astra", provider = .Codex, listed = true, efforts = {.Low, .Medium, .High, .XHigh}})
	append(&per[.Gemini], Model_Entry{id = "gemini-4-carbon", label = "Gemini 4 Carbon", provider = .Gemini, listed = true})
	append(&per[.Acp], Model_Entry{id = "acp:opencode", label = "OpenCode", provider = .Acp, listed = true})
	st := [Agent_Provider]Model_Provider_Status{.Claude = .Ok, .Codex = .Ok, .Gemini = .Ok, .Grok = .Unavailable, .Acp = .Ok}
	models_bank_publish(model_bank_build(&per, st, 1, runtime.heap_allocator()))
	return
}

// Opens the picker under the side chat's box and keeps these models: opening looks for the CLIs again.
@(private = "file")
side_pick_open :: proc(s: ^Shot) {
	bank := models_bank_published()
	side_click(s, g_side.model_r)
	models_bank_publish(bank)
	side_frames(s, 40)
}

@(test)
test_side_chat_picks_its_own_model :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/side-model-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless renderer") do return
	prev := side_models()
	defer models_bank_publish(prev)
	peer, ok := side_app_open(t, home, "dark")
	defer side_app_close(peer)
	if !ok do return
	defer g_app.beh.overlay_count = 0
	s := Shot{w = 1300, h = 800}
	_ = side_chat_open(&g_app, "s-inv")
	side_frames(&s, 20)
	session :: proc() -> ^Store_Thread {return &g_app.client.state.threads[store_find_thread(&g_app.client.state, "s-inv")]}
	efforts := strings.clone(session().efforts, context.allocator)
	defer delete(efforts)
	composer := strings.clone(model_selected_id())
	defer delete(composer)

	// Until one is picked it is the session's.
	testing.expect_value(t, side_model_id(), "claude-opus-5-5")
	side_pick_open(&s)
	testing.expect(t, g_mln.side && behavior_is_open(&g_app.beh, ID_MODE_MENU))
	l := model_line_bounds(g_side.model_r, g_side.pane_r)
	testing.expectf(t, l.x >= g_side.pane_r.x && l.x + l.w <= g_side.pane_r.x + g_side.pane_r.w, "it stays in the pane: %v %v", l, g_side.pane_r)
	for tab in mln_tabs(model_catalog_slice()) do testing.expect(t, !strings.has_prefix(tab.key, "acp:"), tab.key)
	row, listed := model_line_row("claude-sonnet-5-5")
	if !testing.expect(t, listed) do return
	testing.expect(t, row.code.w == 0 && row.modes[.Ultracode].w == 0, "it only answers")
	side_click(&s, Rect{row.hit.x + 10, row.hit.y, 20, row.hit.h})
	testing.expect_value(t, side_model_id(), "claude-sonnet-5-5")
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_MODE_MENU) && g_app.beh.focused_id == ID_SIDE_CHAT, "back to the question")
	side_frames(&s, 30)

	// The level shortcuts, while it is being typed in, are its own.
	_, stepped := effort_step(&g_app, model_spec_by_id(side_model_id()), 1, side = true)
	testing.expect(t, stepped)
	testing.expect_value(t, session().efforts, efforts)

	// Its level with the arrows, and Enter.
	side_pick_open(&s)
	was := chat_effort(side_settings(), model_spec_by_id("claude-sonnet-5-5"))
	side_key_press(&s, .Right)
	side_key_press(&s, .Enter)
	now := chat_effort(side_settings(), model_spec_by_id("claude-sonnet-5-5"))
	testing.expect(t, now != was, "another level")
	side_frames(&s, 30)
	w := ac_drain(peer)
	testing.expect(t, !strings.contains(w, "set_thread_model") && !strings.contains(w, "set_thread_effort"), w)
	testing.expect_value(t, session().model_id, "claude-opus-5-5")
	testing.expect_value(t, session().efforts, efforts)
	testing.expect_value(t, model_selected_id(), composer)

	side_type(&s, "why?")
	side_key_press(&s, .Enter)
	w = ac_drain(peer)
	testing.expect(t, strings.contains(w, fmt.tprintf(`"model_id":"claude-sonnet-5-5","effort":"%s"`, effort_wire(now))), w)

	// Searching leaves out the agents that can't answer one question.
	side_answer("Because.")
	side_pick_open(&s)
	side_type(&s, "open")
	for r in mln_rows(model_catalog_slice()) do testing.expect(t, model_catalog_slice()[r.mi].provider != .Acp)
	g_app.beh.overlay_count = 0

	// Codex is asked, and is who couldn't answer.
	side_model_pick("gpt-6.3-astra")
	g_app.beh.focused_id = ID_SIDE_CHAT
	side_frames(&s, 30)
	side_type(&s, "sure?")
	side_key_press(&s, .Enter)
	testing.expect(t, strings.contains(ac_drain(peer), `"model_id":"gpt-6.3-astra"`))
	th := side_thread("s-inv")
	testing.expect_value(t, th.items[len(th.items) - 1].by, Agent_Provider.Codex)
	side_answer("No.")

	// Another session's side chat goes by its own session, and closing the pane takes the names along.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-nav"))
	_ = side_chat_open(&g_app, "s-nav")
	side_frames(&s, 3)
	testing.expect_value(t, side_model_id(), "claude-opus-5-5")
	side_pick_open(&s)
	side_chat_close(&g_app, "s-nav")
	side_frames(&s, 2)
	testing.expect(t, !g_mln.side && !behavior_is_open(&g_app.beh, ID_MODE_MENU) && !model_line_showing())
}

// PNGs for looking at:
//   odin test src … -define:SIDE_PNG_OUT=/abs/dir -define:ODIN_TEST_NAMES=diri.test_side_chat_png
@(test)
test_side_chat_png :: proc(t: ^testing.T) {
	when SIDE_PNG_OUT == "" do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/home", SIDE_PNG_OUT)
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	defer diri_os_wake_owner_only(false)
	os.set_env("HOME", home)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless renderer") do return
	png :: proc(t: ^testing.T, s: ^Shot, name, theme: string) {
		side_frames(s, 40)
		s.bg[3] = 1
		p := strings.clone_to_cstring(fmt.tprintf("%s/%s-%s.png", SIDE_PNG_OUT, name, theme), context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(p, s.qc, s.w, s.h, &s.bg[0]), name)
	}
	prev := side_models()
	defer models_bank_publish(prev)
	for theme in ([2]string{"dark", "light"}) {
		peer, ok := side_app_open(t, home, theme)
		defer side_app_close(peer)
		if !ok do return
		s := Shot{w = 1300, h = 800}
		side_frames(&s, 20)
		msg_actions_run(&g_app, .Side_Ask, 1)
		png(t, &s, "1-quoted", theme)
		side_type(&s, "Why does account_id come first?")
		side_key_press(&s, .Enter)
		png(t, &s, "2-waiting", theme)
		side_answer(SIDE_ANSWER)
		side_type(&s, "Is the old index safe to drop, or could a report still be using it somewhere?")
		png(t, &s, "3-answered", theme)
		mv := [1]Event{{kind = .Mouse_Move, x = 560, y = 180}} // the reply's own actions
		side_frames(&s, 1, mv[:])
		png(t, &s, "3b-reply-actions", theme)
		mv[0].x = 1000
		side_frames(&s, 1, mv[:])
		png(t, &s, "3c-answer-hover", theme)
		side_key_press(&s, .Enter)
		side_answer("Claude couldn't answer.", true)
		png(t, &s, "4-error", theme)
		side_pick_open(&s)
		png(t, &s, "7-picking", theme)
		row, _ := model_line_row("claude-sonnet-5-5")
		mv[0].x, mv[0].y = row.hit.x + 20, row.cy
		side_frames(&s, 1, mv[:])
		png(t, &s, "7b-another", theme)
		model_line_go("codex")
		png(t, &s, "7c-codex", theme)
		side_model_pick("gpt-6.3-astra")
		g_app.beh.overlay_count = 0
		png(t, &s, "7d-picked", theme)
		s.w = 820
		png(t, &s, "5-narrow", theme)
		side_pick_open(&s)
		png(t, &s, "5b-narrow-picking", theme)
		g_app.beh.overlay_count = 0
		s.w = 1300
		_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-nav"), g_app.active_agent, .Right, true)
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-inv"))
		png(t, &s, "6-split", theme)
	}
}
