package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "../sysport/darwin"
import "../sysport/posix"
import "core:testing"
import "core:thread"
import "core:time"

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

// A conversation id unique to this run: a fake left behind by a crashed run never matches it.
@(private = "file")
dr_uid :: proc(n: int) -> string {
	return fmt.tprintf("d0d0%04x-0000-4000-8000-%012d", n, diri_getpid())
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
	testing.expect(t, !dup_argv_names({"claude", "--resume", id, "--fork-session"}, id), "a branch only reads it")
	testing.expect(t, !dup_argv_names({"claude", "--resume", id, "--no-session-persistence"}, id), "so does a side question")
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
	id := dr_uid(1)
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
	id2 := dr_uid(2)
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

// An update deletes the old app's file while its daemon still runs: the daemon's agents stay Diri
// Odin's own, not "another app's".
@(test)
test_dup_scan_live_owner_file_deleted :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu) // g_dup_claude_home, g_dup_self_exe
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("deleted")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	g_dup_claude_home = home
	g_dup_self_exe = "diri-fake-daemon"
	defer {
		g_dup_claude_home = ""
		g_dup_self_exe = ""
	}
	id := dr_uid(3)
	fake := fmt.tprintf("%s/diri-fake-daemon", dir)
	pidf := fmt.tprintf("%s/pids", dir)
	os.remove(pidf)
	// A fake daemon built here: copying a system program doesn't work, since system programs are
	// arm64e and macOS 15 kills an arm64e binary that isn't Apple's (SIGKILL at exec, even
	// re-signed ad hoc). It forks the "agent" and is orphaned, so nothing but its name ties it to
	// this app.
	src := fmt.tprintf("%s/fake.c", dir)
	_ = os.write_entire_file(src, transmute([]u8)string(DR_FAKE_DAEMON_C))
	cmd := fmt.tprintf(`cc -w -o '%s' '%s' && ('%s' '%s' '%s' </dev/null >/dev/null 2>&1 &)`, fake, src, fake, pidf, id)
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(cmd, context.temp_allocator), nil}
	sh, so, se: i32
	testing.expect(t, diri_proc_spawn_argv(raw_data(argv), nil, &sh, &so, &se) == 0)
	daemon, agent: i32
	for _ in 0 ..< 4000 { // 20 s: compiling is slow on CI's Macs
		if data, err := os.read_entire_file_from_path(pidf, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			parts := strings.fields(string(data), context.temp_allocator)
			if len(parts) == 2 {
				a, _ := strconv.parse_int(parts[0])
				b, _ := strconv.parse_int(parts[1])
				daemon, agent = i32(a), i32(b)
			}
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	code: i32
	_ = diri_proc_wait_nonblock(sh, &code)
	if so >= 0 do diri_fd_close(so)
	if se >= 0 do diri_fd_close(se)
	defer {
		dr_kill(agent)
		dr_kill(daemon)
	}
	testing.expect(t, daemon > 0 && agent > 0, "fake daemon started")
	time.sleep(50 * time.Millisecond)
	testing.expect_value(t, dup_scan_live(id), Dup_Live{odin_pid = agent})
	os.remove(fake)
	testing.expect_value(t, dup_scan_live(id), Dup_Live{odin_pid = agent})
}

// argv: pid file, conversation id. Writes "<own pid> <agent pid>\n", then waits on the agent.
@(private = "file")
DR_FAKE_DAEMON_C :: `#include <stdio.h>
#include <unistd.h>
#include <sys/wait.h>
int main(int argc, char **argv) {
	if (argc < 3) return 2;
	pid_t c = fork();
	if (c == 0) {
		execl("/bin/sh", "/bin/sh", "-c", "while :; do sleep 1; done", "claude", "--resume", argv[2], (char *)0);
		_exit(127);
	}
	FILE *f = fopen(argv[1], "w");
	if (!f || c < 0) return 1;
	fprintf(f, "%d %d\n", (int)getpid(), (int)c);
	fclose(f);
	waitpid(c, 0, 0);
	return 0;
}
`

@(private = "file")
dr_pid_start :: proc(pid: i32) -> (i32, i64) {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return -1, 0
	return i32(bi.pbi_ppid), i64(bi.pbi_start_tvsec)
}

g_dup_test_mu: sync.Mutex

dr_app :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.active_agent = -1
	app.split_vis.resizing_div = -1
	return app
}

dr_row :: proc(app: ^App_State, id, resume, dt: string, ts: i64) -> int {
	i := app.agent_count
	app.agent_count += 1
	a := &app.agents[i]
	a^ = Agent_Thread{data = Terminal_Data{agent = .Claude}, group = -1, sort_ts = ts}
	a.id_len = copy(a.id_buf[:], id)
	a.title_len = copy(a.title_buf[:], "Odin version of diri")
	row_terminal(a).resume_len = copy(row_terminal(a).resume_buf[:], resume)
	row_terminal(a).dterm_id_len = copy(row_terminal(a).dterm_id_buf[:], dt)
	return i
}

// The owner's state: two daemon copies of one conversation plus the Diri 1.0 import row. One row
// stays; the pane offers to close the other running copy. Nothing is ended by the migration.
@(test)
test_dup_reconcile_collapses_rows :: proc(t: ^testing.T) {
	test_app_wide_lock() // g_dterm_sock is the app's daemon socket; the dterm tests attach through it
	defer test_app_wide_unlock()
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	app := dr_app()
	defer free(app)
	id := "3e9eaaac-07db-4cd4-a27e-694ee6be8d67"
	a := dr_row(app, "term-1", id, "dt2ba6affb87768a5a", 1796752968)
	b := dr_row(app, "term-2", id, "dtefa1e53cb32e4a9a", 1796755903)
	c := dr_row(app, "d1-14", id, "", 1796761000)
	u := dr_row(app, "term-3", "4bc4334d-15bd-44a8-a296-ef7f28bc033d", "dtf862afe1b1e24855", 1796670647)
	saved_sock := g_dterm_sock
	defer g_dterm_sock = saved_sock
	g_dterm_sock = "" // no daemon: running copies come from the reply below
	dup_resume_reconcile(app)
	shown := 0
	for i in 0 ..< app.agent_count do if !row_dup_hidden(&app.agents[i]) do shown += 1
	testing.expect_value(t, shown, 2)
	testing.expect(t, !row_dup_hidden(&app.agents[b]), "the newer daemon copy is the row")
	testing.expect(t, row_dup_hidden(&app.agents[a]) && row_dup_hidden(&app.agents[c]) && !row_dup_hidden(&app.agents[u]))

	reply := `{"ev":"term_list","terms":[{"id":"dt2ba6affb87768a5a","running":true},{"id":"dtefa1e53cb32e4a9a","running":true},{"id":"dtf862afe1b1e24855","running":true}]}`
	dup_apply_running(app, reply)
	testing.expect_value(t, int(row_terminal(&app.agents[b]).dup_copies), 2)
	testing.expect_value(t, int(row_terminal(&app.agents[u]).dup_copies), 0)
	extras: [4]int
	testing.expect_value(t, dup_extra_rows(app, b, extras[:], only_running = true), 1)
	testing.expect_value(t, extras[0], a)

	// The focused row wins, and the Diri 1.0 import does not add the conversation again.
	app.active_agent = a
	dup_resume_reconcile(app)
	testing.expect(t, !row_dup_hidden(&app.agents[a]) && row_dup_hidden(&app.agents[b]))
	testing.expect(t, dup_row_with_resume(app, id))

	// A stopped copy (after a restart) is not counted as running.
	dup_apply_running(app, `{"terms":[{"id":"dt2ba6affb87768a5a","running":true},{"id":"dtefa1e53cb32e4a9a","running":false}]}`)
	testing.expect_value(t, int(row_terminal(&app.agents[a]).dup_copies), 0)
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
	testing.expect(t, row_dup_hidden(&app.agents[lazy]))
	testing.expect_value(t, string(g_dup.redirect_buf[:g_dup.redirect_len]), agent_id(&app.agents[keep]))
	g_dup = {}
}

// Another app runs the conversation: nothing starts, the pane holds what there is and says where it
// runs; once that process ends the conversation may start here.
@(private = "file")
dr_tick_until_ended :: proc(app: ^App_State, v: ^Dup_View) {
	for _ in 0 ..< 400 {
		dup_resume_tick(app)
		if v.ended do return
		time.sleep(5 * time.Millisecond)
	}
}

@(test)
test_dup_guard_read_only_elsewhere :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("ro")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	g_dup_claude_home = home // no transcript here
	g_dup_sync_load = true
	g_dup_no_start = true
	defer {
		g_dup_no_start = false
		g_dup_claude_home = ""
		g_dup_sync_load = false
	}
	id := dr_uid(4)
	other := dr_spawn_orphan(dir, id)
	testing.expect(t, other > 0)
	defer dr_kill(other) // also when a check below fails: a leftover would read as live elsewhere

	app := dr_app()
	defer free(app)
	i := dr_row(app, "d1-1", id, "", 30)
	app.active_agent = i
	testing.expect(t, ensure_terminal_spawned(app, i) == nil, "nothing spawned")
	testing.expect_value(t, row_dup_pid(&app.agents[i]), other)
	v := dup_view_find("d1-1")
	testing.expect(t, v != nil && !v.ended)
	testing.expect(t, dup_resume_blocks_spawn(app, i, id), "still blocked while it runs")

	g_dup.last_count = app.agent_count
	dr_kill(other)
	other = 0 // the deferred kill must not hit a reused pid
	app.elapsed_sec = 100
	dr_tick_until_ended(app, v)
	testing.expect(t, v != nil && v.ended, "the other app's process ended")
	testing.expect(t, !dup_resume_blocks_spawn(app, i, id), "it may start here now")
	testing.expect(t, v != nil && v.why == .Not_Found, "the pane says why it has no transcript")
	for &x in g_dup.views do if x.used do dup_view_free_for_test(&x)
	g_dup = {}
}

@(private = "file")
dr_turns :: proc(sb: ^strings.Builder, from, to: int) {
	for i in from ..< to {
		fmt.sbprintf(sb, `{{"type":"user","sessionId":"x","timestamp":"2026-12-08T10:00:00Z","message":{{"role":"user","content":"question %d"}}}}`, i)
		strings.write_byte(sb, '\n')
		fmt.sbprintf(sb, `{{"type":"assistant","sessionId":"x","timestamp":"2026-12-08T10:00:01Z","message":{{"role":"assistant","content":[{{"type":"text","text":"answer %d"}}]}}}}`, i)
		strings.write_byte(sb, '\n')
	}
}

@(test)
test_dup_read_transcript_whole :: proc(t: ^testing.T) {
	dir := dr_dir("whole")
	p := fmt.tprintf("%s/t.jsonl", dir)
	sb := strings.builder_make(context.temp_allocator)
	dr_turns(&sb, 0, 40)
	_ = os.write_entire_file(p, transmute([]u8)strings.to_string(sb))
	lines: [dynamic]Dup_Line
	defer {
		for l in lines do delete(l.text)
		delete(lines)
	}
	end, dropped, ok := dup_read_transcript(p, .Claude, 0, &lines)
	testing.expect(t, ok && !dropped)
	testing.expect_value(t, len(lines), 80) // the whole conversation, not a tail
	testing.expect_value(t, end, i64(strings.builder_len(sb)))
	testing.expect(t, lines[0].user && lines[0].text == "question 0")
	testing.expect(t, !lines[79].user && lines[79].text == "answer 39")
}

// The owner's Diri 1.0 scheduled run: Claude Code 2.1 writes "type" after a long "message" on
// replies, and Diri 1.0 wraps the scheduled prompt in <pasted_content>. Both used to be dropped,
// which left the read-only pane empty.
@(test)
test_dup_transcript_claude_21_lines :: proc(t: ^testing.T) {
	dir := dr_dir("c21")
	p := fmt.tprintf("%s/t.jsonl", dir)
	pad := strings.repeat("x", 1500, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"type":"last-prompt","leafUuid":"u","sessionId":"x"}}`+"\n")
	fmt.sbprintf(&sb, `{{"parentUuid":null,"isSidechain":false,"promptId":"p","type":"user","message":{{"role":"user","content":"<pasted_content id=\"856b\">Check the rollout dashboard and report.</pasted_content id=\"856b\">\n"}},"uuid":"a"}}`+"\n")
	fmt.sbprintf(&sb, `{{"parentUuid":"a","isSidechain":false,"message":{{"id":"m","type":"message","role":"assistant","content":[{{"type":"thinking","thinking":"%s"}}]}},"type":"assistant","uuid":"b"}}`+"\n", pad)
	fmt.sbprintf(&sb, `{{"parentUuid":"b","isSidechain":false,"message":{{"id":"m","type":"message","role":"assistant","content":[{{"type":"text","text":"Error rate is flat at 0.2%%. %s"}}]}},"type":"assistant","uuid":"c"}}`+"\n", pad[:1100])
	_ = os.write_entire_file(p, transmute([]u8)strings.to_string(sb))
	lines: [dynamic]Dup_Line
	defer {
		for l in lines do delete(l.text)
		delete(lines)
	}
	_, _, ok := dup_read_transcript(p, .Claude, 0, &lines)
	testing.expect(t, ok)
	testing.expect_value(t, len(lines), 2)
	if len(lines) == 2 {
		testing.expect_value(t, lines[0].text, "Check the rollout dashboard and report.")
		testing.expect(t, !lines[1].user && strings.has_prefix(lines[1].text, "Error rate is flat"))
	}
	testing.expect_value(t, transcript_unwrap_pasted("a <pasted_content id=\"1\">b</pasted_content id=\"1\"> c"), "a b c")
	testing.expect_value(t, transcript_unwrap_pasted("<system-reminder>x"), "<system-reminder>x")
}

// The transcript is found when the row's cwd is not the session's: a worktree, or another folder.
@(test)
test_dup_transcript_find_any_project_dir :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("find")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	os.make_directory(fmt.tprintf("%s/projects", home))
	g_dup_claude_home = home
	defer g_dup_claude_home = ""
	testing.expect_value(t, dup_claude_project_dir("/Users/x/fun/anara"), "-Users-x-fun-anara")
	testing.expect_value(t, dup_claude_project_dir("/Users/x/fun/anara/.worktrees/feat_a"), "-Users-x-fun-anara--worktrees-feat-a")

	// Started in a worktree; the row's cwd is the repo.
	id := "eeee0000-0000-4000-8000-000000000005"
	wt := fmt.tprintf("%s/projects/-Users-x-fun-anara--worktrees-feat", home)
	os.make_directory(wt)
	_ = os.write_entire_file(fmt.tprintf("%s/%s.jsonl", wt, id), transmute([]u8)string("{}\n"))
	p, why := dup_transcript_find(.Claude, id, "/Users/x/fun/anara")
	testing.expect_value(t, why, Dup_Why.None)
	testing.expect(t, strings.has_prefix(p, wt), "found in the worktree's project dir")

	// The expected dir exists but holds other sessions; the file is in an unrelated dir.
	id2 := "eeee0000-0000-4000-8000-000000000006"
	os.make_directory(fmt.tprintf("%s/projects/-Users-x-fun-anara", home))
	other := fmt.tprintf("%s/projects/-private-tmp-elsewhere", home)
	os.make_directory(other)
	_ = os.write_entire_file(fmt.tprintf("%s/%s.jsonl", other, id2), transmute([]u8)string("{}\n"))
	p, why = dup_transcript_find(.Claude, id2, "/Users/x/fun/anara")
	testing.expect(t, why == .None && strings.has_prefix(p, other))

	// The expected dir wins when it has the file.
	exp := fmt.tprintf("%s/projects/-Users-x-fun-anara/%s.jsonl", home, id2)
	_ = os.write_entire_file(exp, transmute([]u8)string("{}\n"))
	p, why = dup_transcript_find(.Claude, id2, "/Users/x/fun/anara")
	testing.expect_value(t, p, exp)

	// Nowhere: a reason, not a blank.
	p, why = dup_transcript_find(.Claude, "eeee0000-0000-4000-8000-00000000dead", "/Users/x/fun/anara")
	testing.expect(t, len(p) == 0 && why == .Not_Found)
	_, why = dup_transcript_find(.Aider, id, "/Users/x/fun/anara")
	testing.expect_value(t, why, Dup_Why.Unsupported)
}

// A Diri 1.0 record of the conversation with no process running it (a scheduled run that ended,
// a stale Claude session file): the row opens normally.
@(test)
test_dup_record_not_running_opens_normally :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("norun")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	os.make_directory(fmt.tprintf("%s/sessions", home))
	g_dup_claude_home = home
	defer g_dup_claude_home = ""
	id := dr_uid(7)
	// Claude's session file for a process that has exited.
	dead := dr_spawn_orphan(dir, dr_uid(0xaa))
	dr_kill(dead)
	_ = os.write_entire_file(fmt.tprintf("%s/sessions/%d.json", home, dead), transmute([]u8)fmt.tprintf(`{{"pid":%d,"sessionId":"%s","startedAt":1}}`, dead, id))
	app := dr_app()
	defer free(app)
	i := dr_row(app, "d1-7", id, "", 40)
	testing.expect(t, !dup_resume_blocks_spawn(app, i, id), "nothing runs it: open normally")
	testing.expect_value(t, row_dup_pid(&app.agents[i]), 0)
	testing.expect(t, dup_view_find("d1-7") == nil, "no read-only pane")
	g_dup = {}
}

// Another app really runs it: read-only pane with the whole transcript, new lines show up as the
// file grows, and it goes on here once that process ends.
@(test)
test_dup_live_elsewhere_shows_transcript :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("live")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	os.make_directory(fmt.tprintf("%s/projects", home))
	g_dup_claude_home = home
	g_dup_sync_load = true
	g_dup_no_start = true
	defer {
		g_dup_no_start = false
		g_dup_claude_home = ""
		g_dup_sync_load = false
	}
	id := dr_uid(8)
	pdir := fmt.tprintf("%s/projects/-Users-x-fun-anara--worktrees-run", home)
	os.make_directory(pdir)
	path := fmt.tprintf("%s/%s.jsonl", pdir, id)
	sb := strings.builder_make(context.temp_allocator)
	dr_turns(&sb, 0, 3)
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(sb))

	other := dr_spawn_orphan(dir, id)
	testing.expect(t, other > 0)
	defer dr_kill(other)
	app := dr_app()
	defer free(app)
	i := dr_row(app, "d1-8", id, "", 50)
	row_terminal(&app.agents[i]).cwd_len = copy(row_terminal(&app.agents[i]).cwd_buf[:], "/Users/x/fun/anara")
	app.active_agent = i
	testing.expect(t, ensure_terminal_spawned(app, i) == nil, "nothing spawned")
	v := dup_view_find("d1-8")
	testing.expect(t, v != nil)
	if v == nil do return
	testing.expect_value(t, len(v.lines), 6)
	testing.expect_value(t, v.why, Dup_Why.None)

	// The other app writes more.
	dr_turns(&sb, 3, 4)
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(sb))
	g_dup.last_count = app.agent_count
	app.elapsed_sec = 50
	for _ in 0 ..< 200 { // the file's watch fires on its own thread
		dup_resume_tick(app)
		if len(v.lines) == 8 do break
		app.elapsed_sec += 1
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, len(v.lines), 8)
	dup_resume_tick(app)
	pane := app_term_for_agent(app, i)
	testing.expect(t, pane != nil && pane == v.ts, "the pane is a terminal")
	txt := dterm_plain_text(pane, context.temp_allocator)
	testing.expect(t, strings.contains(txt, "> ") && strings.contains(txt, "When it ends there, it continues here"))
	term_write_str(pane, "typed") // no process: typing goes nowhere
	testing.expect(t, !v.ended, "still running")

	dr_kill(other)
	other = 0 // the deferred kill must not hit a reused pid
	app.elapsed_sec = 52
	dr_tick_until_ended(app, v)
	testing.expect(t, v.ended, "it goes on here")
	for &x in g_dup.views do if x.used do dup_view_free_for_test(&x)
	g_dup = {}
}

// A missing transcript says why instead of a blank pane.
@(test)
test_dup_view_missing_says_why :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	dir := dr_dir("miss")
	home := fmt.tprintf("%s/claude-home", dir)
	os.make_directory(home)
	g_dup_claude_home = home
	g_dup_sync_load = true
	g_dup_no_start = true
	defer {
		g_dup_no_start = false
		g_dup_claude_home = ""
		g_dup_sync_load = false
	}
	a: Agent_Thread
	a.id_len = copy(a.id_buf[:], "d1-9")
	a.data = Terminal_Data{agent = .Claude}
	dup_view_open(&a, "acac0000-0000-4000-8000-000000000009", "Diri 1.0")
	v := dup_view_find("d1-9")
	testing.expect(t, v != nil && v.why == .Not_Found && len(v.lines) == 0)
	for &x in g_dup.views do if x.used do dup_view_free_for_test(&x)
	g_dup = {}
}

// ── Two daemon upgrades in a row with a live resumed tab ──────────────────────

dr_free_dterm_inherited :: proc(x: ^Dterm) {
	// exec keeps the PTY master open and the process running; only the old build's memory goes.
	d1h_free(x) // its sockets are close-on-exec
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
	delete(x.d1_sid)
	free(x)
}

// What --daemon-upgrade does to the terminal service, in process: park, write the handoff, drop
// app connections, "exec" (the old build's memory goes, its fds stay), adopt in the new build.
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

dr_pump :: proc(ts: ^Term_Session, want: string, ms: int) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		_ = dterm_client_poll(ts, time.duration_seconds(time.tick_since(start)))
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
	id := dr_uid(5)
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
	testing.expect_value(t, int(row_terminal(&app.agents[i]).dterm_id_len), len("dtupgrade00000001"))

	term_session_destroy(ts) // closing the row ends it
	app.terms[row_terminal(&app.agents[i]).slot.?] = nil
	time.sleep(50 * time.Millisecond)
	dterm_service_stop(true)
	for _ in 0 ..< 100 {
		if dr_count_procs(id) == 0 do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, dr_count_procs(id), 0)
}

// Headless PNGs of the read-only pane from fixture turns:
// odin test ... -define:DUP_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_dup_view_png
DUP_PNG_OUT :: #config(DUP_PNG_OUT, "")

@(test)
test_dup_view_png :: proc(t: ^testing.T) {
	when DUP_PNG_OUT == "" do return
	sync.mutex_lock(&g_dup_test_mu)
	defer sync.mutex_unlock(&g_dup_test_mu)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(DUP_PNG_OUT)
	W, H :: f32(900), f32(640)
	app := dr_app()
	defer free(app)
	i := dr_row(app, "d1-1", dr_uid(9), "", 1)
	row_terminal(&app.agents[i]).dup_ext_pid = 1
	app.active_agent = i
	turns := [?]Dup_Line{
		{true, "Check the PDF engine rollout: error rate, p95 latency and the flag's percentage. Report anything off."},
		{false, "Rollout is at **25%** of workspaces.\n\n- Error rate: 0.21% (flag on) vs 0.19% (off)\n- p95 render: 1.8 s vs 2.4 s\n\nNothing needs action. Next check in 6 hours."},
		{true, "Check the PDF engine rollout again."},
		{false, "Still at 25%. One spike at 14:10 (0.9% for four minutes), back to baseline since. It lines up with a deploy, not the flag:\n\n```\n14:08 deploy api@4c1e2\n14:10 errors 0.9%\n14:14 errors 0.2%\n```"},
	}
	Shot :: struct {name: string, lines: int, why: Dup_Why, app_label: string}
	shots := [?]Shot{
		{"running-in-terminal", len(turns), .None, "Terminal"},
		{"history-not-found", 0, .Not_Found, "Terminal"},
		{"running-elsewhere-unknown-app", 2, .None, ""},
	}
	for sh in shots {
		g_dup = {}
		v := &g_dup.views[0]
		v.used = true
		v.id_len = copy(v.id_buf[:], "d1-1")
		v.agent = .Claude
		v.app_len = copy(v.app_buf[:], sh.app_label)
		v.why = sh.why
		v.size = 1
		v.ts = term_session_create(96, 30, true)
		v.stale = true
		g_dup.last_count = app.agent_count
		app.dark_mode = true
		row_terminal(&app.agents[i]).dup_ext_pid = i32(posix.getpid())
		for k in 0 ..< sh.lines do append(&v.lines, Dup_Line{turns[k].user, strings.clone(turns[k].text)})
		dup_resume_tick(app)
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap, count = 0}
		th := theme_build(.Neutral, true, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		grid := dup_resume_pane(&dl, app, i, Rect{0, 0, W, H}, &th)
		_ = draw_terminal_pane(&dl, app_term_for_agent(app, i), grid, true, &th, 1)
		dup_resume_tick(app)
		dl.count = 0
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		_ = draw_terminal_pane(&dl, app_term_for_agent(app, i), grid, true, &th, 1)
		bg := th.surfaces[0]
		bg[3] = 1
		path := fmt.tprintf("%s/%s.png", DUP_PNG_OUT, sh.name)
		testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
		dup_view_free_for_test(v)
	}
	g_dup = {}
}
