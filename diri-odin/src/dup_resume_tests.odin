package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/darwin"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
dr_dir :: proc(name: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	d := fmt.tprintf("%s/dupres-%s-%d", strings.trim_right(base, "/"), name, diri_getpid())
	os.make_directory(d)
	return d
}

// A fake agent CLI running conversation `id`, orphaned (parent: launchd), so it counts as
// another app's. Returns its pid (from the pid file it writes).
@(private = "file")
dr_spawn_orphan :: proc(dir, id: string) -> i32 {
	script := fmt.tprintf("%s/claude", dir)
	_ = os.write_entire_file(script, transmute([]u8)string("#!/bin/sh\necho $$ > \"$PIDF\"\nwhile :; do sleep 1; done\n"))
	posix.chmod(strings.clone_to_cstring(script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	pidf := fmt.tprintf("%s/pid", dir)
	os.remove(pidf)
	cmd := fmt.tprintf(`PIDF='%s' '%s' --resume %s </dev/null >/dev/null 2>&1 &`, pidf, script, id)
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(cmd, context.temp_allocator), nil}
	pid, so, se: i32
	if diri_proc_spawn_argv(raw_data(argv), nil, &pid, &so, &se) != 0 do return -1
	code: i32
	for _ in 0 ..< 200 {
		if diri_proc_wait_nonblock(pid, &code) != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	if so >= 0 do diri_fd_close(so)
	if se >= 0 do diri_fd_close(se)
	for _ in 0 ..< 400 {
		if data, err := os.read_entire_file_from_path(pidf, context.temp_allocator); err == nil && len(data) > 1 {
			n: i32
			for c in data do if c >= '0' && c <= '9' do n = n * 10 + i32(c - '0')
			return n
		}
		time.sleep(5 * time.Millisecond)
	}
	return -1
}

@(private = "file")
dr_kill :: proc(pid: i32) {
	if pid <= 0 do return
	posix.kill(posix.pid_t(pid), .SIGKILL)
	for _ in 0 ..< 200 {
		if !dup_pid_alive(pid) do return
		time.sleep(5 * time.Millisecond)
	}
}

@(test)
test_dup_argv_and_labels :: proc(t: ^testing.T) {
	id := "3e9eaaac-07db-4cd4-a27e-694ee6be8d67"
	testing.expect(t, dup_argv_names({"claude", "--resume", id}, id))
	testing.expect(t, dup_argv_names({"claude", "--settings", "x", "--session-id", id}, id), "Diri 1.0 starts claude with --session-id")
	testing.expect(t, dup_argv_names({"codex", "resume", id}, id))
	testing.expect(t, dup_argv_names({"claude", fmt.tprintf("--resume=%s", id)}, id))
	testing.expect(t, !dup_argv_names({"tail", "-f", id}, id), "an id as some other argument is not a session")
	testing.expect(t, !dup_argv_names({"zsh", "-c", fmt.tprintf("grep --resume %s", id)}, id), "a shell command line is one argument")
	testing.expect(t, !dup_argv_names({"claude", "--resume", "other-id-123"}, id))
	testing.expect_value(t, dup_app_label_for_path("/Users/x/Applications/diri.app/Contents/Resources/bin/diri-holder"), "Diri 1.0")
	testing.expect_value(t, dup_app_label_for_path("/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"), "Terminal")
	testing.expect_value(t, dup_app_label_for_path("/opt/homebrew/bin/fish"), "")
	testing.expect(t, !dup_id_ok("short") && !dup_id_ok("a b c d e f g h") && dup_id_ok(id))
}

// A conversation run by a process outside Diri Odin is found (argv, and Claude's session file);
// one under this process counts as Diri Odin's own.
@(test)
test_dup_scan_live_owners :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu) // g_dup_claude_home
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("scan")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	os.make_directory(fmt.tprintf("%s/sessions", home))
	id := "aaaabbbb-0000-4000-8000-000000000001"
	g_dup_claude_home = home
	defer g_dup_claude_home = ""

	testing.expect_value(t, dup_scan_live(id), Dup_Live{})

	other := dr_spawn_orphan(dir, id)
	testing.expect(t, other > 0, "fake claude started")
	defer dr_kill(other)
	live := dup_scan_live(id)
	testing.expect_value(t, live.other_pid, other)
	testing.expect_value(t, live.odin_pid, 0)

	// Our own child running the same id is Diri Odin's.
	argv := []cstring{"/bin/sh", "-c", "while :; do sleep 1; done", "claude", "--resume", strings.clone_to_cstring(id, context.temp_allocator), nil}
	pid, so, se: i32
	testing.expect(t, diri_proc_spawn_argv(raw_data(argv), nil, &pid, &so, &se) == 0)
	defer {
		dr_kill(pid)
		code: i32
		_ = diri_proc_wait_nonblock(pid, &code)
		diri_fd_close(so)
		diri_fd_close(se)
	}
	time.sleep(20 * time.Millisecond)
	live = dup_scan_live(id)
	testing.expect_value(t, live.odin_pid, pid)
	testing.expect_value(t, live.other_pid, other)

	// Claude's session file alone (argv without the id) also counts, unless the pid was reused.
	id2 := "aaaabbbb-0000-4000-8000-000000000002"
	_, st := dr_pid_start(other)
	_ = os.write_entire_file(fmt.tprintf("%s/sessions/%d.json", home, other), transmute([]u8)fmt.tprintf(`{{"pid":%d,"sessionId":"%s","startedAt":%d}}`, other, id2, st * 1000))
	testing.expect_value(t, dup_scan_live(id2).other_pid, other)
	_ = os.write_entire_file(fmt.tprintf("%s/sessions/%d.json", home, other), transmute([]u8)fmt.tprintf(`{{"pid":%d,"sessionId":"%s","startedAt":%d}}`, other, id2, (st - 3600) * 1000))
	testing.expect_value(t, dup_scan_live(id2).other_pid, 0)

	// Cost: the whole scan on this Mac.
	t0 := time.tick_now()
	for _ in 0 ..< 5 do _ = dup_scan_live(id)
	ms := time.duration_milliseconds(time.tick_since(t0)) / 5
	fmt.printf("dup_scan_live: %.1f ms\n", ms)
	testing.expect(t, ms < 250, "scan stays a click-time cost")
}

@(private = "file")
dr_pid_start :: proc(pid: i32) -> (i32, i64) {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return -1, 0
	return i32(bi.pbi_ppid), i64(bi.pbi_start_tvsec)
}

g_dup_test_mu: sync.Mutex

@(private = "file")
dr_app :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.active_agent = -1
	app.split_vis.resizing_div = -1
	return app
}

@(private = "file")
dr_row :: proc(app: ^App_State, id, resume, dt: string, ts: i64) -> int {
	i := app.agent_count
	app.agent_count += 1
	a := &app.agents[i]
	a^ = Agent_Thread{kind = .Terminal, term_slot = -1, browser_slot = -1, note_slot = -1, term_agent = .Claude, group = -1, sort_ts = ts}
	a.id_len = copy(a.id_buf[:], id)
	a.title_len = copy(a.title_buf[:], "Odin version of diri")
	a.term_resume_len = copy(a.term_resume_buf[:], resume)
	a.dterm_id_len = copy(a.dterm_id_buf[:], dt)
	return i
}

// The owner's state: two daemon copies of one conversation plus the Diri 1.0 import row. One row
// stays; the pane offers to close the other running copy. Nothing is ended by the migration.
@(test)
test_dup_reconcile_collapses_rows :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	app := dr_app()
	defer free(app)
	id := "3e9eaaac-07db-4cd4-a27e-694ee6be8d67"
	a := dr_row(app, "term-1", id, "dt2ba6affb87768a5a", 1796752968)
	b := dr_row(app, "term-2", id, "dtefa1e53cb32e4a9a", 1796755903)
	c := dr_row(app, "d1-14", id, "", 1796761000)
	u := dr_row(app, "term-3", "4bc4334d-15bd-44a8-a296-ef7f28bc033d", "dtf862afe1b1e24855", 1796670647)
	g_dterm_sock = "" // no daemon: running copies come from the reply below
	dup_resume_reconcile(app)
	shown := 0
	for i in 0 ..< app.agent_count do if !app.agents[i].dup_hidden do shown += 1
	testing.expect_value(t, shown, 2)
	testing.expect(t, !app.agents[b].dup_hidden, "the newer daemon copy is the row")
	testing.expect(t, app.agents[a].dup_hidden && app.agents[c].dup_hidden && !app.agents[u].dup_hidden)

	reply := `{"ev":"term_list","terms":[{"id":"dt2ba6affb87768a5a","running":true},{"id":"dtefa1e53cb32e4a9a","running":true},{"id":"dtf862afe1b1e24855","running":true}]}`
	dup_apply_running(app, reply)
	testing.expect_value(t, int(app.agents[b].dup_copies), 2)
	testing.expect_value(t, int(app.agents[u].dup_copies), 0)
	extras: [4]int
	testing.expect_value(t, dup_extra_rows(app, b, extras[:], only_running = true), 1)
	testing.expect_value(t, extras[0], a)

	// The focused row wins, and the Diri 1.0 import does not add the conversation again.
	app.active_agent = a
	dup_resume_reconcile(app)
	testing.expect(t, !app.agents[a].dup_hidden && app.agents[b].dup_hidden)
	testing.expect(t, dup_row_with_resume(app, id))

	// A stopped copy (after a restart) is not counted as running.
	dup_apply_running(app, `{"terms":[{"id":"dt2ba6affb87768a5a","running":true},{"id":"dtefa1e53cb32e4a9a","running":false}]}`)
	testing.expect_value(t, int(app.agents[a].dup_copies), 0)
	g_dup = {}
}

// Opening a row for a conversation another Diri Odin row runs shows that row instead.
@(test)
test_dup_guard_redirects_to_twin :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	app := dr_app()
	defer free(app)
	id := "cccc0000-0000-4000-8000-000000000003"
	keep := dr_row(app, "term-1", id, "dtaaaaaaaaaaaaaaaa", 10)
	lazy := dr_row(app, "hist-1", id, "", 20)
	testing.expect(t, dup_resume_blocks_spawn(app, lazy, id), "no second process")
	testing.expect(t, app.agents[lazy].dup_hidden)
	testing.expect_value(t, string(g_dup.redirect_buf[:g_dup.redirect_len]), agent_id(&app.agents[keep]))
	g_dup = {}
}

// Another app runs the conversation: nothing starts, the pane is read-only and says where; once
// that process ends, Continue here is offered (and the guard lets it start).
@(test)
test_dup_guard_read_only_elsewhere :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("ro")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	g_dup_claude_home = home // no transcript here: nothing to load in the background
	defer g_dup_claude_home = ""
	id := "dddd0000-0000-4000-8000-000000000004"
	other := dr_spawn_orphan(dir, id)
	testing.expect(t, other > 0)

	app := dr_app()
	defer free(app)
	i := dr_row(app, "d1-1", id, "", 30)
	app.active_agent = i
	testing.expect(t, ensure_terminal_spawned(app, i) == nil, "nothing spawned")
	testing.expect_value(t, app.agents[i].dup_ext_pid, other)
	v := dup_view_find("d1-1")
	testing.expect(t, v != nil && !v.ended)
	testing.expect(t, dup_resume_blocks_spawn(app, i, id), "still blocked while it runs")

	g_dup.last_count = app.agent_count
	dr_kill(other)
	app.elapsed_sec = 100
	dup_resume_tick(app)
	testing.expect(t, v != nil && v.ended, "the other app's process ended")
	testing.expect(t, !dup_resume_blocks_spawn(app, i, id), "Continue here may start it now")
	for &x in g_dup.views do if x.used do delete(x.lines)
	g_dup = {}
}

@(test)
test_dup_load_tail :: proc(t: ^testing.T) {
	dir := dr_dir("tail")
	p := fmt.tprintf("%s/t.jsonl", dir)
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 40 {
		fmt.sbprintf(&sb, `{{"type":"user","sessionId":"x","timestamp":"2026-12-08T10:00:00Z","message":{{"role":"user","content":"question %d"}}}}`, i)
		strings.write_byte(&sb, '\n')
		fmt.sbprintf(&sb, `{{"type":"assistant","sessionId":"x","timestamp":"2026-12-08T10:00:01Z","message":{{"role":"assistant","content":[{{"type":"text","text":"answer %d"}}]}}}}`, i)
		strings.write_byte(&sb, '\n')
	}
	_ = os.write_entire_file(p, transmute([]u8)strings.to_string(sb))
	lines := dup_load_tail(p)
	defer {
		for l in lines do delete(l.text)
		delete(lines)
	}
	testing.expect_value(t, len(lines), DUP_TAIL_MSGS)
	testing.expect(t, len(lines) > 0 && lines[len(lines) - 1].text == "answer 39" && !lines[len(lines) - 1].user)
	testing.expect(t, len(lines) > 1 && lines[len(lines) - 2].text == "question 39" && lines[len(lines) - 2].user)
}

// ── Two daemon upgrades in a row with a live resumed tab ──────────────────────

@(private = "file")
dr_free_dterm_inherited :: proc(x: ^Dterm) {
	// exec keeps the PTY master open and the process running; only the old build's memory goes.
	if x.ts != nil {
		x.ts.master_fd = -1
		x.ts.pid = -1
		x.ts.dterm = false
		term_session_destroy(x.ts)
	}
	delete(x.id)
	delete(x.launch_cwd)
	delete(x.resume)
	delete(x.meta)
	delete(x.restore_note)
	delete(x.rx)
	delete(x.tx)
	delete(x.tin)
	delete(x.fg_sig)
	delete(x.cwd)
	free(x)
}

// What --daemon-upgrade does to the terminal service, in process: park, write the handoff, drop
// app connections, "exec" (the old build's memory goes, its fds stay), adopt in the new build.
@(private = "file")
dr_handoff :: proc(sock, state: string) -> bool {
	context.allocator = runtime.heap_allocator() // the service's memory
	dterm_handoff_park()
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1`)
	fds: [dynamic]i32
	defer delete(fds)
	dterm_handoff_write(&sb, &fds)
	strings.write_byte(&sb, '}')
	dterm_handoff_close_conns()
	g_dterm.stop = true
	g_dterm.park = false
	sync.sema_post(&g_dterm.unpark)
	thread.join(g_dterm.th)
	thread.destroy(g_dterm.th)
	diri_fd_close(g_dterm.wake_r)
	diri_fd_close(g_dterm.wake_w)
	for x in g_dterm.terms do dr_free_dterm_inherited(x)
	delete(g_dterm.terms)
	delete(g_dterm.dir)
	delete(g_dterm.sock_path)
	g_dterm = {}
	v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	if err != .None do return false
	dterm_handoff_adopt(v.(json.Object), proc(fd: int) -> i32 { return i32(fd) })
	return dterm_service_start(sock, state)
}

@(private = "file")
dr_count_procs :: proc(id: string) -> int {
	pids := make([]i32, 8192, context.temp_allocator)
	n := int(darwin.proc_listallpids(raw_data(pids), i32(len(pids) * size_of(i32))))
	buf := make([]u8, TERM_ARGS_MAX, context.temp_allocator)
	argv: [64]string
	c := 0
	for k in 0 ..< clamp(n, 0, len(pids)) {
		_, argc := term_pid_argv(pids[k], buf, argv[:])
		if argc < 2 || !dup_argv_names(argv[:argc], id) do continue
		// A shell's forked child (before it execs `sleep`) carries the same argv: count processes only.
		pp, _ := dr_pid_start(pids[k])
		_, pargc := term_pid_argv(pp, buf, argv[:])
		if pargc >= 2 && dup_argv_names(argv[:pargc], id) do continue
		c += 1
	}
	return c
}

@(private = "file")
dr_pump :: proc(ts: ^Term_Session, want: string, ms: int) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		_ = dterm_client_poll(ts, f32(time.duration_seconds(time.tick_since(start))))
		if strings.contains(dterm_plain_text(ts, context.temp_allocator), want) do return true
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(test)
test_dup_two_upgrades_keep_one_resumed_process :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one daemon service per process
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("upg")
	sock := fmt.aprintf("%s/d.sock", dir)
	defer delete(sock)
	state := fmt.tprintf("%s/state.json", dir)
	id := "eeee0000-0000-4000-8000-000000000005"
	// A fake `claude --resume <id>`: prints a counter so each attach shows live output.
	argv := []cstring{"/bin/sh", "-c", "echo resumed-$$; i=0; while :; do i=$((i+1)); echo tick-$i; sleep 0.05; done", "claude", "--resume", strings.clone_to_cstring(id, context.temp_allocator), nil}
	g_dterm_test_argv = argv
	defer g_dterm_test_argv = nil
	g_dterm_client_watch = false
	defer g_dterm_client_watch = true
	g_dterm_quitting = false
	testing.expect(t, dterm_service_start(sock, state))
	dterm_client_set_daemon_sock(sock)
	defer dterm_client_set_daemon_sock("")

	// The app's row: a resumed Claude tab in the daemon.
	app := dr_app()
	defer free(app)
	i := dr_row(app, "term-1", id, "dtupgrade00000001", 40)
	ts := ensure_terminal_spawned(app, i)
	testing.expect(t, ts != nil && ts.dterm, "runs in the daemon")
	if ts == nil {
		dterm_service_stop(true)
		return
	}
	testing.expect(t, dr_pump(ts, "tick-3", 5000))
	pid0 := g_dterm.terms[0].ts.pid
	testing.expect_value(t, dr_count_procs(id), 1)

	for round in 1 ..= 2 {
		testing.expect(t, dr_handoff(sock, state), fmt.tprintf("upgrade %d", round))
		testing.expect_value(t, len(g_dterm.terms), 1)
		testing.expect_value(t, g_dterm.terms[0].ts.pid, pid0)
		testing.expect(t, g_dterm.terms[0].running, "still running after upgrade")
		// The pane reconnects to the same terminal and keeps streaming.
		testing.expect(t, dr_pump(ts, fmt.tprintf("resumed-%d", pid0), 5000), fmt.tprintf("same process after upgrade %d", round))
		testing.expect(t, !ts.exited, "pane did not end")
		// Its own process counts as Diri Odin's: reattaching is not blocked.
		testing.expect(t, !dup_resume_blocks_spawn(app, i, id))
	}
	list := dterm_request(dterm_sock_path(sock, context.temp_allocator), `{"op":"term_list"}`, context.temp_allocator)
	testing.expect_value(t, strings.count(list, `"id":`), 1)
	testing.expect_value(t, dr_count_procs(id), 1)
	testing.expect_value(t, int(app.agents[i].dterm_id_len), len("dtupgrade00000001"))

	term_session_destroy(ts) // closing the row ends it
	app.terms[app.agents[i].term_slot] = nil
	time.sleep(50 * time.Millisecond)
	dterm_service_stop(true)
	for _ in 0 ..< 100 {
		if dr_count_procs(id) == 0 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, dr_count_procs(id), 0)
}
