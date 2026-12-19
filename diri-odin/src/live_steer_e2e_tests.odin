package diri

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../sysport/posix"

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

// The keys and clicks that steer, through the real app_frame, as the platform sends them: off macOS
// ⌘ is Ctrl (platform_keys.odin). What the app asks of the daemon is read from its socket.
@(test)
test_steer_keys_and_clicks_through_app_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/steer-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	d: Daemon
	store_state_init(&d.state)
	defer {
		diri_os_wake_owner_only(false)
		ac_disconnect(&g_app.client, peer)
		field_clear(&g_app.composer_field)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		store_state_destroy(&d.state)
		state_tail_sent_destroy(&d)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless renderer") do return

	d.state.prefs.onboarding_completed = true
	append(&d.state.groups, Store_Group{name = strings.clone("parser"), path = strings.clone(home)})
	th := Store_Thread{id = strings.clone("t-steer"), title = strings.clone("Steer"), cwd = strings.clone(home), model_id = strings.clone("claude-opus-5-5"), last_provider = .Claude, updated_at = 1, running = true}
	append(&th.messages, Store_Message{from_user = true, model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Count to a thousand")})
	append(&th.messages, Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("one two three")})
	append(&th.queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("then update the changelog"), model_id = strings.clone("claude-opus-5-5"), queued_at = 1})
	append(&d.state.threads, th)
	app_init()
	g_app.ui_view.path = ""
	_ = daemon_client_apply_line(&g_app.client, daemon_build_state_event(&d, tail = &State_Tail{}))
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-steer"))
	live := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "t-steer")]
	live.live_ok, live.steer_ok, live.live_from = true, true, 1 // what the daemon says of a Claude turn that takes input
	peer = ac_connect(&g_app.client) // answer_cards_tests.odin
	if !testing.expect(t, peer >= 0, "socketpair") do return

	frame :: proc(events: []Event = nil) {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	key :: proc(k: Key_Code, mods: u32) {
		ev := [1]Event{{kind = .Key_Down, key = k, mods = mods}}
		frame(ev[:])
		frame()
	}
	when LIVE_PNG_OUT != "" { // the whole window with five queued
		for p, i in ([?]string{"Check that the import still works with empty files", "Rename the settings page", "Run the tests on Linux too", "Then open a pull request"}) {
			append(&live.queued, Queued_Message{id = fmt.aprintf("q-%d", i + 2), prompt = strings.clone(p), model_id = strings.clone("claude-opus-5-5")})
		}
		delete(live.messages[1].text)
		live.messages[1].text = strings.repeat("The parser splits on every newline, so a quoted cell with a line break ends its row early. I'm moving the split after the quote scan and adding two fixtures, then running the whole import again.\n\n", 14)
		for _ in 0 ..< 60 do frame()
		up_ev := [1]Event{{kind = .Scroll, x = 760, y = 300, dy = 260}} // the chat runs under the list
		frame(up_ev[:])
		for _ in 0 ..< 60 do frame()
		lr := g_app.composer_followup_hit.rows[4].row_r
		at := [1]Event{{kind = .Mouse_Move, x = lr.x + 200, y = lr.y + 14}}
		frame(at[:])
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(LIVE_PNG_OUT + "/window.png", context.temp_allocator), qc, 1300, 800, &bg[0]))
		return
	}
	CMD :: MOD_CMD when ODIN_OS == .Darwin else MOD_CTRL // the key a person holds for ⌘
	for _ in 0 ..< 20 do frame()
	_ = ac_drain(peer)

	// At rest a queued message has no buttons; pointing at it shows "Send now", which then stays put
	// as the pointer reaches it.
	fh := &g_app.composer_followup_hit
	if !testing.expectf(t, fh.row_count == 1 && fh.rows[0].steer_r.w == 0, "the queued message is only its text (%d rows)", fh.row_count) do return
	row := fh.rows[0].row_r
	on_row := [1]Event{{kind = .Mouse_Move, x = row.x + 20, y = row.y + row.h * 0.5}}
	frame(on_row[:])
	if !testing.expect(t, fh.rows[0].steer_r.w > 0, "pointing at it shows Send now") do return
	r := fh.rows[0].steer_r
	x, y := r.x + r.w * 0.75, r.y + r.h * 0.5
	mv := [1]Event{{kind = .Mouse_Move, x = x, y = y}}
	frame(mv[:])
	testing.expect_value(t, fh.rows[0].steer_r, r)
	dn := [1]Event{{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)}}
	frame(dn[:])
	up := [1]Event{{kind = .Mouse_Up, x = x, y = y}}
	frame(up[:])
	w := ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"t-steer","queue_id":"q-1"`) && !strings.contains(w, "remove_queued"), "the Steer button steers the queued message: %q", w)

	// ⌘↩ with a draft steers the draft.
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	_ = field_append_text(&g_app.composer_field, "and the tests", true)
	key(.Enter, CMD)
	w = ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"send"`) && strings.contains(w, `"mode":"steer"`) && strings.contains(w, "and the tests"), "⌘↩ steers the draft: %q", w)
	testing.expect_value(t, g_app.composer_field.len, 0)

	// ⌘⇧↩ steers the oldest queued message.
	key(.Enter, CMD | MOD_SHIFT)
	w = ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"t-steer"`), "⌘⇧↩ steers the queued message: %q", w)

	// ⌘↩ with nothing typed steers the oldest queued message too.
	key(.Enter, CMD)
	w = ac_drain(peer)
	testing.expectf(t, strings.contains(w, `"op":"steer_queued","thread_id":"t-steer"`), "⌘↩ with an empty draft steers the queued message: %q", w)
}

@(test)
test_live_claude_steer_real_process :: proc(t: ^testing.T) {
	steer_real_process(t, false)
}

// The same turn, steered by the chat's parent the way diri_send_message asks (agent_send.odin).
@(test)
test_agent_steer_real_process :: proc(t: ^testing.T) {
	steer_real_process(t, true)
}

@(private = "file")
steer_real_process :: proc(t: ^testing.T, by_agent: bool) {
	sync.mutex_lock(&g_dterm_test_mu) // the agent bin override is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir, derr := os.make_directory_temp("", "diri-steer-e2e-*", context.allocator)
	if derr != nil do return
	defer {os.remove_all(dir); delete(dir)}
	python := workspace_find_bin("python" when ODIN_OS == .Windows else "python3")
	if len(python) == 0 {
		log.warn("no Python on PATH: the stand-in agent can't run")
		return
	}
	py := fmt.tprintf("%s/claude.py", dir)
	_ = os.write_entire_file(py, transmute([]u8)string(STEER_AGENT))
	when ODIN_OS == .Windows {
		script := fmt.tprintf("%s/claude.cmd", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("@\"%s\" \"%s\" %%*\r\n", python, py))
	} else {
		script := fmt.tprintf("%s/claude", dir)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\nexec \"%s\" \"%s\" \"$@\"\n", python, py))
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
	if by_agent {
		d.state.threads[0].parent_id = strings.clone("t-boss")
		append(&d.state.threads, Store_Thread{id = strings.clone("t-boss"), title = strings.clone("Boss"), cwd = strings.clone(dir), group_idx = 0})
	}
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

	if by_agent {
		fds: [2]posix.FD
		posix.pipe(&fds)
		defer {posix.close(fds[0]); posix.close(fds[1])}
		daemon_handle_client_line(&d, i32(fds[1]), `{"op":"send","tool":true,"thread_id":"t-steer","mode":"steer","group_idx":0,"model_id":"claude-opus-5-5","prompt":"two","sender_session_id":"t-boss"}`)
		buf: [512]u8
		n := posix.read(fds[0], raw_data(buf[:]), len(buf))
		testing.expect_value(t, strings.trim_space(string(buf[:max(n, 0)])), `{"ev":"mcp_result","ok":true,"delivery":"steered"}`)
	} else {
		testing.expect_value(t, daemon_submit(&d, 0, spec, "two", dir, nil, true), Send_Choice.Live)
	}
	ok = until(&d, 10_000, proc(d: ^Daemon) -> bool {
		th := &d.state.threads[0]
		return !th.running && len(th.messages) == 4 && strings.contains(th.messages[3].text, "steered: ") && strings.has_suffix(th.messages[3].text, "two")
	})
	th := &d.state.threads[0]
	if !testing.expectf(t, ok, "the steer was answered at once: running=%v msgs=%d", th.running, len(th.messages)) do return
	testing.expect_value(t, th.messages[2].text, "two")
	testing.expect(t, strings.has_prefix(th.messages[1].text, "w0 ") && !strings.contains(th.messages[1].text, "w199"), th.messages[1].text)
}
