package diri

import "core:fmt"
import "core:os"

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// ── The rule, case by case ───────────────────────────────────────────────────

@(test)
test_term_end_decide_cases :: proc(t: ^testing.T) {
	Case :: struct {
		launch: Tui_Agent_Kind,
		remote: bool,
		cause:  Remote_End_Cause,
		code:   i32,
		lived:  f64,
		act:    Term_End_Action,
		kind:   Term_End_Kind,
	}
	cases := []Case{
		// Agent tab: back to the login shell, whatever the code (Diri 1.0 rule).
		{.Claude, false, .Exited, 0, 30, .Fallback_Shell, .None},
		{.Codex, false, .Exited, 1, 0.1, .Fallback_Shell, .None},
		// Login shell: clean exit closes; early or failed exit stays with Restart.
		{.Shell, false, .Exited, 0, 5, .Close_Tab, .None},
		{.Shell, false, .Exited, 0, 0.3, .Keep, .Quick},
		{.Shell, false, .Exited, 127, 0.3, .Keep, .Quick},
		{.Shell, false, .Exited, 2, 40, .Keep, .Error},
		{.Generic, false, .Exited, 0, 2, .Close_Tab, .None},
		// Remote.
		{.Shell, true, .Exited, 0, 5, .Close_Tab, .None},
		{.Claude, true, .Exited, 0, 5, .Close_Tab, .None}, // the holder's fallback shell ended
		{.Shell, true, .Exited, 0, 0.2, .Keep, .Remote_Ended},
		{.Shell, true, .Exited, 1, 9, .Keep, .Remote_Ended},
		{.Claude, true, .Gone, -1, 9, .Keep, .Remote_Ended},
		{.Shell, true, .Failed, -1, 0, .Keep, .Remote_Failed},
	}
	for c, i in cases {
		act, kind := term_end_decide(c.launch, c.remote, c.cause, c.code, c.lived)
		testing.expectf(t, act == c.act && kind == c.kind, "case %d: got %v/%v want %v/%v", i, act, kind, c.act, c.kind)
	}
}

@(test)
test_term_end_copy_never_shows_raw_codes :: proc(t: ^testing.T) {
	testing.expect_value(t, term_end_reason(.EN, .Remote_Ended, "forge"), "This session ended on forge")
	testing.expect_value(t, term_end_reason(.EN, .Error, ""), "The shell exited with an error")
	testing.expect_value(t, term_end_card_text(.EN, .Remote_Ended, -1, "forge"), "Ended on forge")
	testing.expect_value(t, term_end_card_text(.EN, .Remote_Ended, 0, "forge"), "Ended on forge")
	testing.expect_value(t, term_end_card_text(.EN, .Remote_Ended, 2, "forge"), "Ended on forge, exit code 2")
	testing.expect_value(t, term_end_card_text(.EN, .Error, 3, ""), "Exited with code 3")
	testing.expect_value(t, term_end_card_text(.EN, .None, 0, ""), "")
	for loc in Locale do for s in Term_End_Str do testing.expectf(t, len(tetr(loc, s)) > 0, "%v %v empty", loc, s)
}

// ── Local state machine through the frame tick ───────────────────────────────

@(private = "file")
one_term_app :: proc(ts: ^Term_Session) -> ^App_State {
	app := new(App_State)
	app.active_agent = -1
	app.terms[0] = ts
	app.agents[0] = Agent_Thread{data = Terminal_Data{slot = 0}, group = -1}
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "term-1")
	app.agent_count = 1
	return app
}

@(private = "file")
exited_shell :: proc(code: i32, lived: f64) -> ^Term_Session {
	ts := term_session_create(80, 24)
	ts.launch_agent = .Shell
	ts.exited = true
	ts.exit_code = code
	ts.end.spawn_s = term_end_now() - lived
	return ts
}

@(test)
test_term_end_tick_local_shell :: proc(t: ^testing.T) {

	// Clean exit after a while: the tab closes.
	{
		app := one_term_app(exited_shell(0, 5))
		defer free(app)
		term_end_tick(app)
		testing.expect_value(t, app.agent_count, 0)
		testing.expect(t, app.terms[0] == nil)
	}
	// Non-zero: kept, dimmed, code only in the card.
	{
		ts := exited_shell(2, 5)
		app := one_term_app(ts)
		defer {term_session_destroy(ts); free(app)}
		term_feed(ts, transmute([]u8)string("$ make\r\nerror\r\n"))
		term_end_tick(app)
		testing.expect_value(t, app.agent_count, 1)
		testing.expect_value(t, ts.end.kind, Term_End_Kind.Error)
		testing.expect(t, !ts.end.blank)
		testing.expect(t, term_end_row_ended(app, 0))
		testing.expect_value(t, term_end_card_line(app, 0), "Exited with code 2")
		testing.expect_value(t, term_end_tooltip(.EN, ts), "Exited with code 2")
		// The bottom band takes room from the grid; nothing else reaches the dead process.
		vp := Rect{0, 0, 800, 400}
		testing.expect_value(t, term_end_grid_rect(ts, vp).h, 400 - TERM_END_BAND_H)
		testing.expect(t, term_handle_key_event(ts, Event{kind = .Key_Down, key = .A}))
		testing.expect_value(t, ts.end.req, Term_End_Req.None)
		ts.end.btn = {Rect{600, 360, 80, 28}, Rect{690, 360, 60, 28}}
		testing.expect(t, term_handle_mouse_down(ts, vp, Event{kind = .Mouse_Down, x = 700, y = 370}))
		testing.expect_value(t, ts.end.req, Term_End_Req.Close)
		ts.end.req = .None
	}
	// Quick exit, even clean: kept, message centred on an empty pane.
	{
		ts := exited_shell(0, 0.2)
		app := one_term_app(ts)
		defer {term_session_destroy(ts); free(app)}
		term_end_tick(app)
		testing.expect_value(t, ts.end.kind, Term_End_Kind.Quick)
		testing.expect(t, ts.end.blank)
		testing.expect_value(t, term_end_grid_rect(ts, Rect{0, 0, 800, 400}).h, 400)
		// Return asks for a restart.
		testing.expect(t, term_handle_key_event(ts, Event{kind = .Key_Down, key = .Enter}))
		testing.expect_value(t, ts.end.req, Term_End_Req.Restart)
		ts.end.req = .None
	}
}

// A tab whose worktree couldn't be made runs nothing, says why, and Return makes the worktree again.
@(test)
test_term_end_no_worktree :: proc(t: ^testing.T) {
	@(static) asked: int
	asked = 0
	was := g_term_end_make_worktree
	defer g_term_end_make_worktree = was
	g_term_end_make_worktree = proc(app: ^App_State, id, folder, base: string, agent: Tui_Agent_Kind, sandbox: bool) {
		if id == "term-1" && folder == "/w/app" && base == "release" && agent == .Claude && !sandbox do asked += 1
	}
	app := one_term_app(nil)
	defer free(app)
	app.agents[0].data = Terminal_Data{agent = .Claude, wt_pending = true}
	td := row_terminal(&app.agents[0])
	td.cwd_len = copy(td.cwd_buf[:], "/w/app")
	app.agents[0].turn = .Working

	term_end_worktree_failed(app, "gone", "release", "x", false) // its tab was closed
	testing.expect(t, app.terms[0] == nil && td.wt_pending)
	term_end_worktree_failed(app, "term-1", "release", "ambiguous object name: 'release'", false)
	ts := row_term(app, &app.agents[0])
	if !testing.expect(t, ts != nil) do return
	testing.expect(t, !td.wt_pending && app.agents[0].turn == .Idle)
	_ = term_session_poll(ts, 1)
	term_end_tick(app)
	testing.expect(t, ts.pid <= 0 && ts.end.kind == .No_Worktree && ts.end.blank, "no shell in the project folder")
	testing.expect(t, ensure_terminal_spawned(app, 0) == ts, "selecting it starts nothing")
	testing.expect_value(t, term_end_tooltip(.EN, ts), "ambiguous object name: 'release'")

	testing.expect(t, term_handle_key_event(ts, Event{kind = .Key_Down, key = .Enter}))
	term_end_tick(app)
	testing.expect_value(t, asked, 1)
	testing.expect(t, td.wt_pending && row_term(app, &app.agents[0]) == nil)
}

// zsh in a HOME without .zshrc opens its first-run setup prompt, which swallows `exit`. The
// variable is set here, before the test runner starts its threads: setenv adding a variable
// reallocates the environment, and a test forking at that moment on another thread passes the
// freed array to its child, which then dies before printing anything.
@(init, private = "file")
term_end_test_zdotdir :: proc "contextless" () {
	when ODIN_TEST {
		context = runtime.default_context()
		zdot :: "/tmp/diri-term-end-zdotdir"
		os.make_directory(zdot)
		_ = os.write_entire_file(zdot + "/.zshrc", nil)
		os.set_env("ZDOTDIR", zdot)
	}
}

// The real path: a login shell in a PTY exits with an error, Return restarts it in the same tab
// (output kept), then a clean `exit` closes the tab.
@(test)
test_term_end_real_shell_error_restart_close :: proc(t: ^testing.T) {
	// ZDOTDIR is set before any test thread starts (term_end_test_zdotdir).
	g_term_parse_deadline = {} // a test that ran app frames on this thread leaves its last one
	// Wide enough that `exit 3` never wraps: bash's prompt carries the host name, and on a CI
	// runner (`iad20-eo1212-60c9599c-….local:tmp runner$ `) 80 columns put the 3 on the next row.
	ts := term_session_create(240, 24)
	if !testing.expect(t, term_session_spawn(ts, .Shell, "/tmp")) do return
	app := one_term_app(ts)
	defer free(app)
	defer if app.agent_count > 0 do term_session_destroy(ts)

	run_until :: proc(app: ^App_State, ts: ^Term_Session, ms: int, done: proc(app: ^App_State, ts: ^Term_Session) -> bool) -> bool {
		for _ in 0 ..< ms / 10 {
			if app.agent_count > 0 do _ = term_session_poll(ts, 0)
			term_end_tick(app)
			if done(app, ts) do return true
			time.sleep(10 * time.Millisecond)
		}
		return false
	}
	// Typed before its prompt, a line is lost when the shell takes over the terminal.
	prompts :: proc(ts: ^Term_Session) -> int {return strings.count(string(term_extract_all_for_test(ts)), "% ") + strings.count(string(term_extract_all_for_test(ts)), "$ ")}
	testing.expect(t, run_until(app, ts, 15_000, proc(app: ^App_State, ts: ^Term_Session) -> bool {return prompts(ts) > 0}), "prompt")
	time.sleep(1200 * time.Millisecond)
	term_write_str(ts, "exit 3\r")
	ok := run_until(app, ts, 15_000, proc(app: ^App_State, ts: ^Term_Session) -> bool {return ts.end.kind != .None})
	if !testing.expect(t, ok) do return
	testing.expect_value(t, ts.end.kind, Term_End_Kind.Error)
	testing.expect_value(t, ts.end.code, i32(3))
	testing.expect_value(t, app.agent_count, 1)

	testing.expect(t, term_handle_key_event(ts, Event{kind = .Key_Down, key = .Enter}))
	term_end_tick(app)
	testing.expect_value(t, ts.end.kind, Term_End_Kind.None)
	testing.expect(t, !ts.exited && ts.pid > 0)
	testing.expect(t, strings.contains(string(term_extract_all_for_test(ts)), "exit 3"))

	before, prompted := prompts(ts), false
	for _ in 0 ..< 1500 {
		_ = term_session_poll(ts, 0)
		if prompted = prompts(ts) > before; prompted do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, prompted, "prompt after restart")
	time.sleep(1200 * time.Millisecond)
	// `exit 0`, not a bare `exit`: that returns the last status, and macOS's /etc/bashrc ends on a
	// test for /etc/bashrc_$TERM_PROGRAM that fails for any terminal but Apple's, so a login bash
	// starts with $? = 1.
	term_write_str(ts, "exit 0\r")
	closed := run_until(app, ts, 15_000, proc(app: ^App_State, ts: ^Term_Session) -> bool {return app.agent_count == 0})
	testing.expect(t, closed)
}

// Primary screen + scrollback text, for assertions.
term_extract_all_for_test :: proc(ts: ^Term_Session) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for line in ts.sb_lines {
		for c in line do strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
		strings.write_byte(&sb, '\n')
	}
	for c, i in ts.primary.cells {
		strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
		if (i + 1) % ts.primary.cols == 0 do strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

// ── Remote endings and the launch reconcile ──────────────────────────────────

@(private = "file")
remote_reset :: proc() {
	delete(g_remote.records)
	delete(g_remote.hosts)
	delete(g_remote.conns)
	for c in g_remote.closed do delete(c)
	delete(g_remote.closed)
	delete(g_remote.links)
}

@(test)
test_term_end_remote_endings_and_launch_reconcile :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps g_remote, which other tests' frames read
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.heap_allocator()
	saved := g_remote
	defer g_remote = saved
	remote_gone_keeps_tab_clean_exit_closes(t)
	launch_reconcile_rule(t)
}

@(private = "file")
remote_gone_keeps_tab_clean_exit_closes :: proc(t: ^testing.T) {
	g_remote = {no_persist = true, booted = true}
	defer remote_reset()
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, nil)
	app := new(App_State)
	defer free(app)
	app.active_agent = -1
	for sid in ([]string{"aaaa00000001", "aaaa00000002"}) {
		r := Remote_Record{sid = strings.clone(sid), host = "forge", agent = .Claude, ts = 1}
		append(&g_remote.records, r)
		_ = remote_make_row(app, r, false)
	}
	// Both rows show a pane (attached panes; no host link in this test).
	tss: [2]^Term_Session
	for i in 0 ..< 2 {
		ts := term_session_create(80, 24)
		ts.remote = true
		term_end_attach_remote(ts, &g_remote.records[i])
		ts.end.spawn_s -= 10
		term_feed(ts, transmute([]u8)string("old output\r\n"))
		app.terms[i] = ts
		row_terminal(&app.agents[i]).slot = i
		tss[i] = ts
	}
	defer for i in 0 ..< 2 do if app.terms[i] != nil do term_session_destroy(app.terms[i])

	// Gone on the host: kept, with its output, dimmed, and the card says where.
	remote_end_apply(app, "forge", Remote_Exit{sid = "aaaa00000001", code = -1, cause = .Gone})
	testing.expect_value(t, tss[0].end.kind, Term_End_Kind.Remote_Ended)
	testing.expect(t, !tss[0].end.blank)
	testing.expect_value(t, term_end_reason(.EN, tss[0].end.kind, term_end_host(tss[0])), "This session ended on forge")
	testing.expect(t, term_end_row_ended(app, 0))
	testing.expect_value(t, term_end_card_line(app, 0), "Ended on forge")
	testing.expect_value(t, app.agent_count, 2)

	// Its login shell exited cleanly: the tab closes and the record goes.
	remote_end_apply(app, "forge", Remote_Exit{sid = "aaaa00000002", code = 0, cause = .Exited})
	testing.expect_value(t, app.agent_count, 1)
	testing.expect_value(t, remote_record_index("aaaa00000002"), -1)
	testing.expect(t, app.terms[1] == nil)
}

// One test owns g_remote at a time: the runner is multithreaded and g_remote is global.
@(private = "file")
launch_reconcile_rule :: proc(t: ^testing.T) {
	g_remote = {no_persist = true, booted = true}
	defer remote_reset()
	cn := new(Remote_Conn)
	defer {delete(cn.listed); free(cn)}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge"})
	append(&g_remote.conns, cn)
	app := new(App_State)
	defer free(app)
	app.active_agent = -1
	Rec :: struct {
		sid:       string,
		touched:   bool,
		from_disk: bool,
	}
	recs := []Rec{
		{"bbbb00000001", false, true},  // gone, never typed into: removed
		{"bbbb00000002", true, true},   // gone, used: kept as ended
		{"bbbb00000003", false, true},  // still running: untouched
		{"bbbb00000004", false, false}, // started in this run: never removed by the launch check
		{"bbbb00000005", false, true},  // listed but dead: removed
	}
	for rr in recs {
		r := Remote_Record{sid = strings.clone(rr.sid), host = "forge", agent = .Shell, touched = rr.touched, from_disk = rr.from_disk, ts = 1}
		append(&g_remote.records, r)
		_ = remote_make_row(app, r, false)
	}
	append(&cn.listed, Remote_Listed{sid = "bbbb00000003", alive = true}, Remote_Listed{sid = "bbbb00000005", alive = false, code = 0})

	remote_launch_reconcile(app, 0)
	testing.expect_value(t, remote_record_index("bbbb00000001"), -1)
	testing.expect_value(t, remote_record_index("bbbb00000005"), -1)
	testing.expect_value(t, app.agent_count, 3)
	ri := remote_record_index("bbbb00000002")
	if testing.expect(t, ri >= 0) do testing.expect_value(t, g_remote.records[ri].end_kind, Term_End_Kind.Remote_Ended)
	ri = remote_record_index("bbbb00000003")
	if testing.expect(t, ri >= 0) do testing.expect_value(t, g_remote.records[ri].end_kind, Term_End_Kind.None)
	ri = remote_record_index("bbbb00000004")
	if testing.expect(t, ri >= 0) do testing.expect_value(t, g_remote.records[ri].end_kind, Term_End_Kind.None)
	// Closed sids are never re-adopted from a later list.
	found := false
	for c in g_remote.closed do if c == "bbbb00000001" do found = true
	testing.expect(t, found)

	// Only the first list after launch decides: later lists leave the rest alone.
	clear(&cn.listed)
	remote_launch_reconcile(app, 0)
	testing.expect_value(t, app.agent_count, 3)
	testing.expect(t, remote_record_index("bbbb00000003") >= 0)
}

@(test)
test_term_end_touched_persists :: proc(t: ^testing.T) {
	recs := []Remote_Record{
		{sid = "cccc00000001", host = "forge", agent = .Shell, touched = true, ts = 1},
		{sid = "cccc00000002", host = "forge", agent = .Codex, ts = 2},
	}
	js := remote_sessions_json(recs)
	back := remote_parse_sessions(transmute([]u8)js, context.temp_allocator)
	if !testing.expect_value(t, len(back), 2) do return
	testing.expect(t, back[0].touched && back[0].from_disk)
	testing.expect(t, !back[1].touched && back[1].from_disk)
	testing.expect(t, !strings.contains(js, `"cccc00000002","host":"forge","agent":"Codex","cwd":"","project":"","title":"","parent":"","touched"`))
}

// ── An agent that ends at once, and finding one to start ─────────────────────

@(test)
test_term_agent_quit_note :: proc(t: ^testing.T) {
	testing.expect_value(t, term_agent_quit_note(.Claude, 1, 0.4), "Claude Code closed right after it started (exit code 1).")
	testing.expect_value(t, term_agent_quit_note(.Claude, 0, 0.4), "Claude Code closed right after it started.")
	testing.expect_value(t, term_agent_quit_note(.Claude, -1073741515, 0.4), "Claude Code closed right after it started (exit code 0xC0000135).")
	testing.expect_value(t, term_agent_quit_note(.Claude, 0, 600), "") // quit after use: nothing to explain
	testing.expect_value(t, term_agent_quit_note(.Shell, 1, 0.4), "")
}

// Windows installs have no execute bit and carry an extension (claude.exe from the installer,
// claude.cmd from npm). Not finding them made every new Claude Code tab a plain shell.
@(test)
test_agent_launch_finds_installed_agent :: proc(t: ^testing.T) {
	home := fmt.tprintf("%s/agent-find-%d", TEST_TMP, os.get_pid())
	defer os.remove_all(home)
	bin := fmt.tprintf("%s/.local/bin", home)
	_ = os.make_directory_all(bin)
	when ODIN_OS == .Windows {
		_ = os.write_entire_file(fmt.tprintf("%s/claude.cmd", bin), transmute([]u8)string("@echo off\r\n"))
		testing.expect(t, strings.has_suffix(d1_find_bin("claude", home), "/.local/bin/claude.cmd"), d1_find_bin("claude", home))
		_ = os.write_entire_file(fmt.tprintf("%s/claude.exe", bin), transmute([]u8)string("MZ"))
		testing.expect(t, strings.has_suffix(d1_find_bin("claude", home), "/.local/bin/claude.exe"), d1_find_bin("claude", home))
		testing.expect_value(t, d1_find_bin(fmt.tprintf("%s/claude", bin), home), fmt.tprintf("%s/claude.exe", bin))
		testing.expect(t, !d1_login_shell_ok("/usr/bin/bash"))
	} else {
		_ = os.write_entire_file(fmt.tprintf("%s/claude", bin), transmute([]u8)string("exit 0\n"))
		_ = os.chmod(fmt.tprintf("%s/claude", bin), {.Read_User, .Write_User, .Execute_User})
		testing.expect_value(t, d1_find_bin("claude", home), fmt.tprintf("%s/claude", bin))
	}
	testing.expect_value(t, d1_find_bin("no-such-agent-xyz", home), "")
	// Installed and no Diri 1.0 settings: the ordinary launch runs it, not a shell with a note.
	p, use := d1_launch_plan(.Claude, "", home, "", nil, home, "")
	testing.expectf(t, !use, "a shell instead: %s", p.note)
}
