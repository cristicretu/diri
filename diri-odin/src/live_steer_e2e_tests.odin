package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Steering a real process: a stand-in `claude` that streams slowly, reads its stdin while it
// works and, like Claude Code, drops the reply for a `priority:"now"` message and answers that.

@(private = "file")
STEER_AGENT :: `import json, sys, threading, queue, time
q = queue.Queue()
def rd():
    for line in sys.stdin:
        try: q.put(json.loads(line))
        except ValueError: pass
    q.put(None)
threading.Thread(target=rd, daemon=True).start()
def out(**o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t): out(type="stream_event", event={"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}, parent_tool_use_id=None)
def control(m): out(type="control_response", response={"subtype": "success", "request_id": m.get("request_id"), "response": {}})
def text(m): return m["message"]["content"][0]["text"]
out(type="system", subtype="init", session_id="sess-steer")
waiting, eof = [], False
def take(block):
    global eof
    while True:
        try: m = q.get(block, 60)
        except queue.Empty: return None
        if m is None: eof = True; return None
        if m.get("type") == "control_request": control(m); continue
        if m.get("type") == "user": return m
while True:
    m = waiting.pop(0) if waiting else (None if eof else take(True))
    if m is None: break
    while m is not None:
        out(**{**m, "isReplay": True})
        cut = None
        words = 200 if text(m) == "one" else 1
        for i in range(words):
            delta("w%d " % i if words > 1 else "steered: " + text(m))
            time.sleep(0.05 if words > 1 else 0)
            n = None if eof else take(False)
            if n is not None and n.get("priority") == "now": cut = n; break
            if n is not None: waiting.append(n)
        if cut is not None:
            out(type="result", subtype="success", is_error=False, result="", terminal_reason="aborted_streaming", session_id="sess-steer")
            m = cut
            continue
        out(type="result", subtype="success", is_error=False, result="", session_id="sess-steer")
        m = None
`

@(test)
test_live_claude_steer_real_process :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the agent bin override is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, derr := os.make_directory_temp("", "diri-steer-e2e-*", context.allocator)
	if derr != nil do return
	defer {os.remove_all(dir); delete(dir)}
	py := fmt.tprintf("%s/claude.py", dir)
	_ = os.write_entire_file(py, transmute([]u8)string(STEER_AGENT))
	when ODIN_OS == .Windows {
		script := fmt.tprintf("%s/claude.cmd", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("@python \"%s\" %%*\r\n", py))
	} else {
		script := fmt.tprintf("%s/claude", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\nexec python3 \"%s\" \"$@\"\n", py))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	g_ask_agent_bin_override[.Claude] = strings.clone(script)
	defer {delete(g_ask_agent_bin_override[.Claude]); g_ask_agent_bin_override[.Claude] = ""}

	d: Daemon
	d.listen_fd = -1
	d.state_path = fmt.aprintf("%s/state.json", dir)
	store_state_init(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("proj"), path = strings.clone(dir)})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-steer"), title = strings.clone("Steer"), model_id = strings.clone("claude-opus-5-5"), cwd = strings.clone(dir), group_idx = 0, named = true})
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids)
		for &tj in d.title_jobs do daemon_title_job_destroy(&tj)
		delete(d.title_jobs)
		store_state_destroy(&d.state)
		delete(d.state_path)
	}
	until :: proc(d: ^Daemon, ms: f64, cond: proc(d: ^Daemon) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_milliseconds(time.tick_since(start)) < ms {
			daemon_poll_jobs(d)
			if cond(d) do return true
			time.sleep(5 * time.Millisecond)
		}
		return false
	}
	spec := model_spec_by_id("claude-opus-5-5")
	testing.expect_value(t, daemon_submit(&d, 0, spec, "one", dir, nil), Send_Choice.Start)
	if !testing.expect(t, len(d.jobs) == 1, "the agent started") do return
	ok := until(&d, 10_000, proc(d: ^Daemon) -> bool {
		return len(d.jobs) == 1 && d.jobs[0].live.ready && strings.contains(d.state.threads[0].messages[1].text, "w3 ")
	})
	if !testing.expect(t, ok, "the agent read the first message and is answering it") do return
	testing.expect(t, d.state.threads[0].running)
	live_sync_thread(&d, &d.state.threads[0])
	testing.expect(t, d.state.threads[0].live_ok && d.state.threads[0].steer_ok, "the app is told a steer goes in")

	testing.expect_value(t, daemon_submit(&d, 0, spec, "two", dir, nil, true), Send_Choice.Live)
	ok = until(&d, 10_000, proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return !th.running && len(th.messages) == 4 && strings.contains(th.messages[3].text, "steered: two")
	})
	th := &d.state.threads[0]
	if !testing.expectf(t, ok, "the steer was answered at once: running=%v msgs=%d", th.running, len(th.messages)) do return
	testing.expect_value(t, th.messages[2].text, "two")
	testing.expect(t, strings.has_prefix(th.messages[1].text, "w0 ") && !strings.contains(th.messages[1].text, "w199"), th.messages[1].text)
}
