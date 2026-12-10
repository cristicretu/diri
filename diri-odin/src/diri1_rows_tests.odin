package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// What a Diri 1.0 session becomes in the sidebar, across launches (diri1_rows.odin), how it starts
// (diri1_launch.odin), and on another machine (diri1_remote.odin). Synthetic 1.0 folders only.
// DIRI1_COMPARE_DIR=<copy of a 1.0 folder> also checks that folder, session by session.

@(private = "file")
d1t_dir :: proc(name: string) -> string {
	d := fmt.tprintf("/private/tmp/d1t-%s-%d", name, os.get_pid())
	_ = os.remove_all(d)
	_ = os.make_directory_all(d)
	return d
}

@(private = "file")
d1t_write :: proc(path, body: string) {
	_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(private = "file")
d1t_exec :: proc(path, body: string) {
	d1t_write(path, body)
	_ = os.chmod(path, {.Read_User, .Write_User, .Execute_User})
}

@(private = "file")
d1t_app :: proc() -> ^App_State {
	a := new(App_State)
	a.active_agent, a.prev_active_agent = -1, -1
	a.prefs_synced_once = true
	a.notes_hydrated = true
	return a
}

@(private = "file")
d1t_free :: proc(a: ^App_State) {
	d1_rows_destroy(&a.d1_rows)
	for k in a.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(a.ui_view.entries)
	free(a)
}

@(private = "file")
d1t_run :: proc(a: ^App_State, dir: string) -> int {
	scan := diri1_scan_dir(dir)
	defer diri1_scan_destroy(&scan)
	return apply_diri1_migration_scan(a, &scan)
}

// The next launch: a new app that only has the file the last one left.
@(private = "file")
d1t_relaunch :: proc(a: ^App_State) -> ^App_State {
	d1_rows_sync(a)
	js := d1_rows_json(&a.d1_rows)
	b := d1t_app()
	d1_rows_parse(&b.d1_rows, transmute([]u8)js)
	b.d1_rows.loaded = true
	_ = d1_rows_show(b)
	return b
}

@(private = "file")
d1t_row :: proc(a: ^App_State, sid: string) -> ^Agent_Thread {
	i := find_agent_idx_by_id(a, d1_row_id(d1_sid_hash(sid)))
	return i < 0 ? nil : &a.agents[i]
}

@(private = "file")
d1t_session :: proc(id, kind, extra: string) -> string {
	return fmt.tprintf(`{{"id":"%s","kind":%s,"cwd":"/w/app","projectID":"p1","status":{{"idle":{{}}}},"createdAt":1756217000000,"updatedAt":1756218200000%s}}`, id, kind, extra)
}

@(private = "file")
d1t_state :: proc(sessions: []string, more := "") -> string {
	return fmt.tprintf(`{{"version":1,"projects":[{{"id":"p1","root":"/w/app","name":"app"}}],"sessions":[%s]%s}}`, strings.join(sessions, ",", context.temp_allocator), more)
}

@(test)
test_d1_rows_stay_the_same_rows :: proc(t: ^testing.T) {
	dir := d1t_dir("rows")
	defer os.remove_all(dir)
	claude :: `{"claudeCode":{}}`
	base := []string{
		d1t_session("s-a", claude, `,"title":"Renamed","titleSource":1,"agentSessionID":"11111111-1111-1111-1111-111111111111","pinned":true`),
		d1t_session("s-b", `{"codex":{}}`, `,"title":"Second","titleSource":2,"agentSessionID":"th-b","parent":"s-a"`),
		d1t_session("s-c", `{"shell":{}}`, `,"title":"zsh","titleSource":3`),
		d1t_session("s-arch", claude, `,"title":"Done","titleSource":2,"agentSessionID":"22222222-2222-2222-2222-222222222222","archivedAt":1756218100000`),
		d1t_session("s-d", claude, `,"title":"Fourth","titleSource":2`),
	}
	d1t_write(fmt.tprintf("%s/state.json", dir), d1t_state(base))

	a := d1t_app()
	testing.expect_value(t, d1t_run(a, dir), 5)
	testing.expect_value(t, d1t_run(a, dir), 0) // again: nothing twice
	testing.expect_value(t, a.agent_count, 5)
	for sid in ([?]string{"s-a", "s-b", "s-c", "s-d", "s-arch"}) {
		r := d1t_row(a, sid)
		testing.expectf(t, r != nil, "%s has a row", sid)
		if r == nil do continue
		testing.expect_value(t, r.kind, Session_Kind.Terminal) // never a chat
		testing.expect_value(t, string(r.diri1_source_buf[:r.diri1_source_len]), sid)
		testing.expect_value(t, r.dterm_id_len, 0) // nothing started
		testing.expect(t, r.browser_slot == -1 && r.note_slot == -1 && r.term_slot == -1)
	}
	testing.expect(t, d1t_row(a, "s-a").pinned)
	testing.expect_value(t, string(d1t_row(a, "s-b").parent_id_buf[:d1t_row(a, "s-b").parent_id_len]), agent_id(d1t_row(a, "s-a")))
	v, has := ui_view_get(&a.ui_view, agent_id(d1t_row(a, "s-arch")))
	testing.expect(t, has && v.settled_at == 1756218200, "archived is settled")

	// Closed, renamed, unpinned and un-settled in Odin: all of it lasts.
	id := strings.clone(agent_id(d1t_row(a, "s-d")), context.temp_allocator)
	testing.expect(t, agent_remove_at_for_test(a, find_agent_idx_by_id(a, id)))
	r := d1t_row(a, "s-a")
	r.title_len = copy(r.title_buf[:], "My name")
	r.pinned = false
	v.settled_at = 0
	_ = ui_view_put(&a.ui_view, agent_id(d1t_row(a, "s-arch")), v)
	b := d1t_relaunch(a)
	defer d1t_free(b)
	d1t_free(a)
	testing.expect_value(t, b.agent_count, 4)
	testing.expect_value(t, string(d1t_row(b, "s-a").title_buf[:d1t_row(b, "s-a").title_len]), "My name")
	testing.expect(t, !d1t_row(b, "s-a").pinned)
	_, settled := ui_view_get(&b.ui_view, agent_id(d1t_row(b, "s-arch")))
	testing.expect(t, !settled, "archived settles a row once")

	// Asked for again from History or ⌘K: the same terminal row.
	testing.expect(t, !d1_open_conversation(b, "not-from-1.0"))
	testing.expect(t, d1_row_find(&b.d1_rows, d1_sid_hash("s-d")).closed)

	// 1.0 kept running: a new session, a new title on one Odin renamed and on one it didn't, and a
	// conversation that got its id since.
	later := []string{
		d1t_session("s-a", claude, `,"title":"Changed in 1.0","titleSource":1,"agentSessionID":"11111111-1111-1111-1111-111111111111","pinned":true`),
		d1t_session("s-b", `{"codex":{}}`, `,"title":"Second, longer","titleSource":2,"agentSessionID":"th-b2","parent":"s-a"`),
		d1t_session("s-c", `{"shell":{}}`, `,"title":"zsh","titleSource":3`),
		d1t_session("s-d", claude, `,"title":"Fourth","titleSource":2`),
		d1t_session("s-new", claude, `,"title":"New","titleSource":2`),
	}
	d1t_write(fmt.tprintf("%s/state.json", dir), d1t_state(later))
	testing.expect_value(t, d1t_run(b, dir), 1)
	testing.expect(t, d1t_row(b, "s-new") != nil)
	testing.expect(t, d1t_row(b, "s-d") == nil, "a closed row stays closed")
	testing.expect(t, d1t_row(b, "s-arch") != nil, "gone from 1.0, still here")
	testing.expect_value(t, string(d1t_row(b, "s-a").title_buf[:d1t_row(b, "s-a").title_len]), "My name")
	testing.expect_value(t, string(d1t_row(b, "s-b").title_buf[:d1t_row(b, "s-b").title_len]), "Second, longer")
	testing.expect_value(t, string(d1t_row(b, "s-b").term_resume_buf[:d1t_row(b, "s-b").term_resume_len]), "th-b2")
}

// close_session_at without its undo entry and daemon calls.
@(private = "file")
agent_remove_at_for_test :: proc(a: ^App_State, i: int) -> bool {
	if i < 0 do return false
	for j in i ..< a.agent_count - 1 do a.agents[j] = a.agents[j + 1]
	a.agent_count -= 1
	split_on_agent_closed(a, i)
	return true
}

@(test)
test_d1_split_tabs_come_over_once :: proc(t: ^testing.T) {
	dir := d1t_dir("split")
	defer os.remove_all(dir)
	a := d1t_app()
	defer d1t_free(a)
	ss := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 4 do append(&ss, d1t_session(fmt.tprintf("s%d", i), `{"shell":{}}`, fmt.tprintf(`,"title":"t%d","titleSource":2`, i)))
	// One pane on the left, two on the right above one whose session is gone.
	pane :: `{{"type":"pane","id":"p%d","sessionId":"%s"}}`
	layout := fmt.tprintf(`,"workspaceState":{{"workspaces":[{{"id":"w","tabs":[{{"id":"tab-1","focusedPane":"p1","layout":{{"type":"split","axis":"horizontal","fraction":0.25,"first":%s,"second":{{"type":"split","axis":"vertical","fraction":0.5,"first":%s,"second":{{"type":"split","axis":"horizontal","fraction":0.5,"first":%s,"second":%s}}}}}}}}]}}]}}`,
		fmt.tprintf(pane, 0, "s0"), fmt.tprintf(pane, 1, "s1"), fmt.tprintf(pane, 2, "s2"), fmt.tprintf(pane, 3, "s-gone"))
	d1t_write(fmt.tprintf("%s/state.json", dir), d1t_state(ss[:], layout))
	scan := diri1_scan_dir(dir)
	defer diri1_scan_destroy(&scan)
	_ = apply_diri1_migration_scan(a, &scan)
	testing.expect(t, a.splits[0].active)
	testing.expect_value(t, a.splits[0].pane_count, 3)
	testing.expect_value(t, a.splits[0].focused, 1)
	testing.expect_value(t, a.splits[0].nodes[0].ratio, f32(0.25))
	testing.expect(t, split_tree_valid(&a.splits[0]))
	for p in 0 ..< 3 do testing.expect_value(t, split_pane_id(&a.splits[0], p), d1_row_id(d1_sid_hash(fmt.tprintf("s%d", p))))
	a.splits[0] = {} // taken apart in Odin
	_ = apply_diri1_migration_scan(a, &scan)
	testing.expect(t, !a.splits[0].active, "not put back together")
}

@(test)
test_d1_more_sessions_than_rows :: proc(t: ^testing.T) {
	dir := d1t_dir("many")
	defer os.remove_all(dir)
	N :: 1200
	P :: 300
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"projects":[`)
	for i in 0 ..< P do fmt.sbprintf(&sb, `%s{{"id":"p%d","root":"/w/p%d","name":"p%d"}}`, i > 0 ? "," : "", i, i, i)
	strings.write_string(&sb, `],"sessions":[`)
	for i in 0 ..< N do fmt.sbprintf(&sb, `%s{{"id":"s%d","kind":{{"claudeCode":{{}}}},"cwd":"/w/p%d","projectID":"p%d","title":"T%d","titleSource":2,"createdAt":1756217000000,"updatedAt":%d}}`, i > 0 ? "," : "", i, i % P, i % P, i, 1756218200000 + i * 1000)
	strings.write_string(&sb, "]}")
	d1t_write(fmt.tprintf("%s/state.json", dir), strings.to_string(sb))
	a := d1t_app()
	defer d1t_free(a)
	room := MAX_AGENTS - D1_IMPORT_RESERVE
	testing.expect_value(t, d1t_run(a, dir), room)
	testing.expect_value(t, a.d1_rows.waiting, N - room)
	testing.expect_value(t, len(a.d1_rows.rows), N) // every one is recorded
	testing.expect(t, d1t_row(a, fmt.tprintf("s%d", N - 1)) != nil, "the newest are shown")
	testing.expect(t, d1t_row(a, "s0") == nil)
	testing.expect_value(t, a.group_count, MAX_GROUPS)
	lost := 0
	for i in 0 ..< a.agent_count do if a.agents[i].group < 0 && a.agents[i].term_cwd_len == 0 do lost += 1
	testing.expect_value(t, lost, 0) // a row past the project limit has no project but keeps its folder
	// Room appears: the next ones come in.
	for _ in 0 ..< 10 do _ = agent_remove_at_for_test(a, 0)
	d1_rows_sync(a)
	testing.expect_value(t, d1_rows_show(a), 10)
	testing.expect_value(t, a.d1_rows.waiting, N - room - 10)
}

@(test)
test_d1_broken_and_odd_state_files :: proc(t: ^testing.T) {
	dir := d1t_dir("broken")
	defer os.remove_all(dir)
	st := fmt.tprintf("%s/state.json", dir)
	two := []string{d1t_session("s1", `{"shell":{}}`, `,"title":"one","titleSource":2`), d1t_session("s2", `{"shell":{}}`, `,"title":"two","titleSource":2`)}
	whole := d1t_state(two)

	// Cut off in the middle of the second session: the first is still there.
	d1t_write(st, whole[:strings.index(whole, `"title":"two"`)])
	s := diri1_scan_dir(dir)
	testing.expect_value(t, len(s.sessions), 1)
	testing.expect(t, s.broken)
	diri1_scan_destroy(&s)

	// 1.0 moved the broken file aside and started an empty list elsewhere: only the .corrupt is left.
	_ = os.rename(st, fmt.tprintf("%s.corrupt", st))
	s = diri1_scan_dir(dir)
	testing.expect_value(t, len(s.sessions), 1)
	diri1_scan_destroy(&s)

	// A readable state.json wins over an old .corrupt, and a closed session's leftover folder is not a session.
	d1t_write(st, d1t_state(two[1:]))
	d1t_write(fmt.tprintf("%s/sessions/s-old/recovery.json", dir), `{"version":1,"sessionId":"s-old","manifestId":"claude-code","cwd":"/w/app","createdAt":1756217000000}`)
	s = diri1_scan_dir(dir)
	testing.expect_value(t, len(s.sessions), 1)
	testing.expect_value(t, s.sessions[0].source_id, "s2")
	diri1_scan_destroy(&s)

	// No state at all: the folders are all there is.
	_ = os.remove(st)
	_ = os.remove(fmt.tprintf("%s.corrupt", st))
	s = diri1_scan_dir(dir)
	testing.expect_value(t, len(s.sessions), 1)
	testing.expect_value(t, s.sessions[0].source_id, "s-old")
	diri1_scan_destroy(&s)

	// Wrong types, unknown fields, no version, control characters and a long title of wide characters.
	long := strings.repeat("日本語", 40, context.temp_allocator)
	d1t_write(st, fmt.tprintf(`{{"future":[1],"projects":{{}},"sessions":[7,null,{{"id":5}},{{"id":"odd","kind":{{"claudeCode":{{}}}},"cwd":"/w/o'dd \"x\"","title":"a\u0007b\n%s","titleSource":2,"updatedAt":"soon","pinned":"yes"}}]}}`, long))
	a := d1t_app()
	defer d1t_free(a)
	testing.expect_value(t, d1t_run(a, dir), 1)
	if r := d1t_row(a, "odd"); r != nil {
		title := string(r.title_buf[:r.title_len])
		testing.expect(t, strings.has_prefix(title, "ab 日本語") && !strings.contains_rune(title, '�') && len(title) <= 96)
		testing.expect_value(t, string(r.term_cwd_buf[:r.term_cwd_len]), `/w/o'dd "x"`)
	}
}

// ── Starting ─────────────────────────────────────────────────────────────────

@(private = "file")
d1t_cmd :: proc(p: ^D1_Launch_Plan) -> string {
	return len(p.argv) == 0 ? "" : p.argv[len(p.argv) - 1]
}

@(test)
test_d1_every_agent_resumes_its_own_conversation :: proc(t: ^testing.T) {
	home := d1t_dir("agents")
	defer os.remove_all(home)
	cwd := fmt.tprintf("%s/w", home)
	_ = os.make_directory_all(cwd)
	Case :: struct {agent: Tui_Agent_Kind, want: string}
	cases := [?]Case{
		{.Codex, "codex resume id-1"}, {.Gemini, "gemini --resume id-1"}, {.Antigravity, "agy --conversation id-1"},
		{.Cursor, "cursor-agent --resume id-1"}, {.Droid, "droid --resume id-1"}, {.Copilot, "copilot --resume=id-1"},
		{.OpenCode, "opencode -s id-1"}, {.Kilo, "kilo -s id-1"}, {.Pi, "pi --session id-1"}, {.Kimi, "kimi --session id-1"},
		{.Hermes, "hermes --resume id-1"}, {.Qoder, "qodercli --resume id-1"}, {.Aider, "aider --restore-chat-history"},
		{.Claude, "claude --session-id id-1"}, // never written to disk: that id, from the start
	}
	l := D1_Launch{sid = "s"}
	for c in cases {
		p, use := d1_launch_plan(c.agent, "id-1", cwd, "", &l, home, "/bin/zsh")
		testing.expect(t, use && p.runs)
		testing.expect_value(t, p.argv[0], "/bin/zsh")
		testing.expectf(t, strings.has_suffix(d1t_cmd(&p), c.want), "%v: %s", c.agent, d1t_cmd(&p))
	}
	// Without an id, or with no way to name one: a new conversation that says so, never the last one.
	for k in Tui_Agent_Kind {
		if k == .Shell || k == .Generic do continue
		p, _ := d1_launch_plan(k, "", cwd, "", &l, home, "/bin/zsh")
		c := d1t_cmd(&p)
		c = c[strings.index(c, "exit 127'"):]
		testing.expectf(t, !strings.contains(c, "--continue") && !strings.contains(c, "--last") && !strings.contains(c, " -c"), "%v opens the last conversation: %s", k, c)
		if k != .Aider do testing.expectf(t, strings.contains(c, "so this is a new one."), "%v says nothing", k)
	}
	// Written: resumed. In the account's own folder too.
	acct := D1_Launch{sid = "s", cfg = "~/.claude-work", args = {"--model", "opus", "--continue", "--permission-mode", "plan"}}
	d1t_write(fmt.tprintf("%s/.claude-work/projects/-w/id-1.jsonl", home), "{}")
	p, _ := d1_launch_plan(.Claude, "id-1", cwd, "", &acct, home, "/bin/zsh", {"--mcp-config", "x.json"})
	c := d1t_cmd(&p)
	testing.expect(t, strings.has_suffix(c, "claude --resume id-1 --model opus --permission-mode plan --mcp-config x.json"), c)
	testing.expect(t, strings.contains(c, fmt.tprintf("CLAUDE_CONFIG_DIR=%s/.claude-work", home)))
	testing.expect(t, strings.contains(c, "-u ANTHROPIC_API_KEY"))
}

@(test)
test_d1_missing_folder_or_agent_is_a_shell_with_the_command :: proc(t: ^testing.T) {
	home := d1t_dir("missing")
	defer os.remove_all(home)
	proj := fmt.tprintf("%s/proj", home)
	_ = os.make_directory_all(proj)
	gone := fmt.tprintf("%s/trees/it's gone", home)
	l := D1_Launch{sid = "s"}
	p, use := d1_launch_plan(.Codex, "th-1", gone, proj, &l, home, "/bin/zsh")
	testing.expect(t, use && !p.runs && p.agent == .Shell)
	testing.expect_value(t, p.cwd, proj)
	testing.expect(t, strings.contains(p.note, "no longer exists") && strings.contains(p.note, `'\''s gone' && codex resume th-1`), p.note)
	p, _ = d1_launch_plan(.Codex, "th-1", gone, "/nowhere", &l, home, "/bin/zsh")
	testing.expect_value(t, p.cwd, home)
	p, _ = d1_launch_plan(.Shell, "", gone, proj, &l, home, "/bin/zsh")
	testing.expect(t, p.agent == .Shell && strings.contains(p.note, "so this shell starts in"))
	// Odin's own rows get the same when their folder is gone, and are left alone otherwise.
	_, use = d1_launch_plan(.Shell, "", proj, proj, nil, home, "/bin/zsh")
	testing.expect(t, !use)
	p, use = d1_launch_plan(.Claude, "id-1", gone, proj, nil, home, "/bin/zsh")
	testing.expect(t, use && p.cwd == proj)

	// The agent isn't there: the script says so with the command and ends, which leaves the login shell.
	custom := D1_Launch{sid = "s", bin = "no-such-agent-d1t", name = "Mine", rargs = {"open", "id 7"}, args = {"--fast"}}
	p, _ = d1_launch_plan(.Generic, "id 7", proj, proj, &custom, home, "/bin/sh")
	testing.expect(t, p.runs)
	st, out, _, _ := proc_exec({command = p.argv[:]}, context.temp_allocator)
	testing.expect_value(t, st.exit_code, 127)
	testing.expect(t, strings.contains(string(out), "no-such-agent-d1t is not installed on this Mac. Once it is, run: no-such-agent-d1t open 'id 7' --fast"), string(out))

	// There: it runs with exactly those arguments.
	d1t_exec(fmt.tprintf("%s/bin/mine", home), "#!/bin/sh\nprintf '<%s>' \"$@\"\n")
	custom.bin = fmt.tprintf("%s/bin/mine", home)
	p, _ = d1_launch_plan(.Generic, "id 7", proj, proj, &custom, home, "/bin/sh")
	st, out, _, _ = proc_exec({command = p.argv[:]}, context.temp_allocator)
	testing.expect_value(t, st.exit_code, 0)
	testing.expect(t, strings.has_suffix(string(out), "<open><id 7><--fast>"), string(out))
}

@(test)
test_d1_custom_agents_and_launch_settings :: proc(t: ^testing.T) {
	dir := d1t_dir("custom")
	defer os.remove_all(dir)
	d1t_write(fmt.tprintf("%s/state.json", dir), d1t_state({
		d1t_session("s1", `{"agent":{"id":"mytool"}}`, `,"title":"x","titleSource":2,"agentSessionID":"conv-9"`),
		d1t_session("s2", `{"codex":{}}`, `,"title":"y","titleSource":2,"agentSessionID":"th-2","accountProfile":{"id":"work","agent":"codex","configHome":"/h/.codex-work"}`),
	}))
	d1t_write(fmt.tprintf("%s/manifests/overrides/mytool.json", dir), `{"id":"mytool","agent":{"id":"mytool","displayName":"My Tool","binary":"mytool","conversation":{"resume":{"exactArgs":["open","{id}"]}}}}`)
	d1t_write(fmt.tprintf("%s/agents.json", dir), `{"version":1,"targets":{"local":{"codex":{"executablePath":"/opt/x/codex","launchArgs":["--model","o9"]}}}}`)
	s := diri1_scan_dir(dir)
	defer diri1_scan_destroy(&s)
	testing.expect_value(t, len(s.sessions), 2)
	for &e in s.sessions {
		switch e.source_id {
		case "s1":
			testing.expect_value(t, e.agent, Tui_Agent_Kind.Generic)
			testing.expect_value(t, e.launch.bin, "mytool")
			testing.expect_value(t, e.launch.name, "My Tool")
			testing.expectf(t, len(e.launch.rargs) == 2 && e.launch.rargs[1] == "conv-9", "%v", e.launch.rargs)
		case "s2":
			testing.expect_value(t, e.launch.bin, "/opt/x/codex")
			testing.expect_value(t, e.launch.cfg, "/h/.codex-work")
			testing.expectf(t, len(e.launch.args) == 2 && e.launch.args[1] == "o9", "%v", e.launch.args)
		}
	}
}

// ── Another machine ──────────────────────────────────────────────────────────

@(private = "file")
d1t_remote_run :: proc(home: string, argv: []string, input: string) -> (int, string) {
	inp := fmt.tprintf("%s/in", home)
	d1t_write(inp, input)
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "/usr/bin/env", "-i", fmt.tprintf("HOME=%s", home), fmt.tprintf("PATH=%s/bin:/usr/bin:/bin", home), "SHELL=/bin/echo", "/bin/sh", "-c", fmt.tprintf(`i=$1; shift; exec "$@" <"$i"`), "x", inp)
	append(&cmd, ..argv)
	st, out, _, _ := proc_exec({command = cmd[:]}, context.temp_allocator)
	return st.exit_code, string(out)
}

@(test)
test_d1_remote_session_resumes_on_its_host :: proc(t: ^testing.T) {
	home := d1t_dir("host") // stands for the host's home folder
	defer os.remove_all(home)
	work := fmt.tprintf("%s/app", home)
	_ = os.make_directory_all(work)
	d1t_exec(fmt.tprintf("%s/bin/codex", home), "#!/bin/sh\necho \"ran in $(pwd) with $* home=$CODEX_HOME\"\n")
	d1t_exec(fmt.tprintf("%s/bin/claude", home), "#!/bin/sh\necho \"claude $*\"\n")
	l := D1_Launch{sid = "s-remote", cfg = "~/.codex-work", args = {"--model", "o9"}}
	js := proc(l: ^D1_Launch, resume: string) -> string {
		sb := strings.builder_make(context.temp_allocator)
		d1_launch_write(&sb, l)
		s := strings.to_string(sb)
		return fmt.tprintf(`%s,"resume":"%s"}`, s[:len(s) - 1], resume)
	}
	code, out := d1t_remote_run(home, d1_remote_argv(js(&l, "th-7"), .Codex, work), "")
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(out, fmt.tprintf("app with resume th-7 --model o9 home=%s/.codex-work", home)), out)

	none := D1_Launch{sid = "s-remote"}
	id :: "33333333-3333-3333-3333-333333333333"
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, id), .Claude, work), "")
	testing.expect(t, strings.contains(out, "claude --session-id " + id), out)
	d1t_write(fmt.tprintf("%s/.claude/projects/-app/%s.jsonl", home, id), "{}")
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, id), .Claude, work), "")
	testing.expect(t, strings.contains(out, "claude --resume " + id), out)

	// Folder gone, agent gone, plain shell.
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, "th-7"), .Codex, "/no/such/dir"), "")
	testing.expect(t, strings.contains(out, "no longer exists on this machine: /no/such/dir") && !strings.contains(out, "ran in"), out)
	code, out = d1t_remote_run(home, d1_remote_argv(js(&none, "x-1"), .Droid, work), "")
	testing.expect(t, code == 127 && strings.contains(out, "droid is not installed on this machine."), out)
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, ""), .Shell, work), "")
	testing.expect_value(t, strings.trim_space(out), "-l") // SHELL=/bin/echo stands for the login shell

	// 1.0's helper still runs it there. Not run a second time unless the person says so.
	d1t_exec(fmt.tprintf("%s/bin/holder", home), "#!/bin/sh\n\"$1\" 300 & echo $! >\"$2\"; wait\n")
	holder, herr := os.process_start({command = {"/bin/sh", fmt.tprintf("%s/bin/holder", home), "/bin/sleep", fmt.tprintf("%s/agent.pid", home), "__holder"}})
	testing.expect(t, herr == nil)
	pid := ""
	for _ in 0 ..< 200 {
		if b, e := os.read_entire_file_from_path(fmt.tprintf("%s/agent.pid", home), context.temp_allocator); e == nil && len(b) > 1 {
			pid = strings.trim_space(string(b))
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	d1t_write(fmt.tprintf("%s/.local/state/diri/sessions/s-remote/session.json", home), fmt.tprintf(`{{"holderPid":%d,"processState":{{"state":"running","pid":%s}}}}`, holder.pid, pid))
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, "th-7"), .Codex, work), "") // Ctrl-D
	testing.expect(t, strings.contains(out, "still running in Diri 1.0") && !strings.contains(out, "ran in"), out)
	k, _, _, _ := proc_exec({command = {"/bin/kill", "-0", pid}}, context.temp_allocator)
	testing.expect_value(t, k.exit_code, 0) // left alone
	_, out = d1t_remote_run(home, d1_remote_argv(js(&none, "th-7"), .Codex, work), "\n") // Return
	testing.expect(t, strings.contains(out, "with resume th-7"), out)
	k, _, _, _ = proc_exec({command = {"/bin/kill", "-0", pid}}, context.temp_allocator)
	testing.expect(t, k.exit_code != 0, "ended there before starting here")
	_, _ = os.process_wait(holder)
}

// ── Settings, hosts, notes ───────────────────────────────────────────────────

@(test)
test_d1_notes_follow_until_edited :: proc(t: ^testing.T) {
	root := d1t_dir("notes")
	defer os.remove_all(root)
	src, dst := fmt.tprintf("%s/d1", root), fmt.tprintf("%s/odin", root)
	d1t_write(fmt.tprintf("%s/notes/n1.md", src), "# One\nfirst ![](assets/n1/p.png) end")
	d1t_write(fmt.tprintf("%s/notes/assets/n1/p.png", src), "png")
	d1t_write(fmt.tprintf("%s/notes/n2.md", src), "# Two\nbody")
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	testing.expect_value(t, d1_auto_notes(&m, src, dst), 2)
	testing.expect_value(t, d1_auto_notes(&m, src, dst), 0)
	f1, f2 := fmt.tprintf("%s/diri1-n1.json", dst), fmt.tprintf("%s/diri1-n2.json", dst)
	b, _ := os.read_entire_file_from_path(f1, context.temp_allocator)
	pic := fmt.tprintf("%s/diri1-assets/n1/p.png", dst)
	testing.expect(t, strings.contains(string(b), pic) && os.exists(pic), "the picture is a file here now")
	// 1.0 changed both; Odin had edited the second.
	m.has_seen = true
	m2 := diri1_marker_parse(transmute([]u8)diri1_marker_json(&m))
	defer diri1_marker_destroy(&m2)
	d1t_write(fmt.tprintf("%s/notes/n1.md", src), "# One\nsecond")
	d1t_write(fmt.tprintf("%s/notes/n2.md", src), "# Two\nother")
	d1t_write(f2, `{"id":"diri1-n2","title":"Mine","blocks":[]}`)
	testing.expect_value(t, d1_auto_notes(&m2, src, dst), 1)
	b, _ = os.read_entire_file_from_path(f1, context.temp_allocator)
	testing.expect(t, strings.contains(string(b), "second"))
	b, _ = os.read_entire_file_from_path(f2, context.temp_allocator)
	testing.expect(t, strings.contains(string(b), "Mine"))
	// Removed in Odin: stays removed.
	_ = os.remove(f1)
	d1t_write(fmt.tprintf("%s/notes/n1.md", src), "# One\nthird")
	testing.expect_value(t, d1_auto_notes(&m2, src, dst), 0)
}

// ── Session by session ───────────────────────────────────────────────────────

// Every session in state.json, read here on its own, against the rows the import made. Prints ids,
// kinds and what is different; never titles or folders.
@(private = "file")
d1t_compare :: proc(t: ^testing.T, dir: string, list: bool) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/state.json", dir), context.temp_allocator)
	testing.expect(t, err == nil)
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	testing.expect(t, jerr == .None)
	root, _ := v.(json.Object)
	arr, _ := root["sessions"].(json.Array)
	a := d1t_app()
	defer d1t_free(a)
	_ = d1t_run(a, dir)
	n, same := 0, 0
	for e in arr {
		o := e.(json.Object) or_continue
		sid := json_obj_str(o, "id", "")
		kind, _ := d1_kind_id(o["kind"])
		if kind == "note" do continue
		n += 1
		r := d1t_row(a, sid)
		remote := len(json_obj_str(o, "host", "")) > 0
		if r == nil {
			testing.expectf(t, remote, "%s (%s) has no row", sid, kind)
			if list do fmt.printfln("%s  %-12s -> %s", sid, kind, remote ? "waits for its host" : "NO ROW")
			continue
		}
		bad := make([dynamic]string, context.temp_allocator)
		if r.kind != .Terminal do append(&bad, "not a terminal")
		if want := d1_one_line(json_obj_str(o, "title", "")); json_obj_int(o, "titleSource", 1) != 0 && len(want) > 0 && want != string(r.title_buf[:r.title_len]) do append(&bad, "title")
		cwd := json_obj_str(o, "cwd", "")
		if got := string(r.term_cwd_buf[:r.term_cwd_len]); got != strings.trim_right(cwd, "/") && got != json_obj_str(o, "terminalCwd", "") do append(&bad, "folder")
		if want := json_obj_str(o, "agentSessionID", ""); len(want) > 0 && want != string(r.term_resume_buf[:r.term_resume_len]) do append(&bad, "conversation")
		if json_obj_bool(o, "pinned", false) != r.pinned do append(&bad, "pinned")
		arch := "archivedAt" in o
		if vv, _ := ui_view_get(&a.ui_view, agent_id(r)); arch != (vv.settled_at > 0) do append(&bad, "archived")
		if p := json_obj_str(o, "parent", ""); len(p) > 0 && d1t_row(a, p) != nil && string(r.parent_id_buf[:r.parent_id_len]) != d1_row_id(d1_sid_hash(p)) do append(&bad, "parent")
		if len(bad) == 0 do same += 1
		testing.expectf(t, len(bad) == 0, "%s: %v", sid, bad[:])
		if list do fmt.printfln("%s  %-12s -> %v terminal, %s%s%s%s", sid, kind, r.term_agent, r.term_resume_len > 0 ? "resumes its conversation" : (r.term_agent == .Shell ? "shell" : "no id in 1.0: new conversation"), r.pinned ? ", pinned" : "", arch ? ", settled" : "", r.parent_id_len > 0 ? ", child" : "")
	}
	testing.expect_value(t, a.agent_count + a.d1_rows.waiting, n)
	if list do fmt.printfln("%d sessions, %d rows, %d the same", n, a.agent_count, same)
}

@(test)
test_d1_every_session_has_its_row :: proc(t: ^testing.T) {
	dir := d1t_dir("compare")
	defer os.remove_all(dir)
	ss := make([dynamic]string, context.temp_allocator)
	kinds := [?]string{`{"claudeCode":{}}`, `{"codex":{}}`, `{"gemini":{}}`, `{"shell":{}}`, `{"generic":{"command":"htop"}}`, `{"agent":{"id":"pi"}}`, `{"agent":{"id":"opencode"}}`, `{"agent":{"id":"antigravity"}}`, `{"agent":{"id":"cursor"}}`, `{"agent":{"id":"droid"}}`, `{"agent":{"id":"copilot"}}`, `{"agent":{"id":"amp"}}`, `{"agent":{"id":"aider"}}`, `{"agent":{"id":"cline"}}`, `{"agent":{"id":"devin"}}`, `{"agent":{"id":"grok"}}`, `{"agent":{"id":"hermes"}}`, `{"agent":{"id":"kilo"}}`, `{"agent":{"id":"kimi"}}`, `{"agent":{"id":"kiro"}}`, `{"agent":{"id":"maki"}}`, `{"agent":{"id":"qoder"}}`, `{"agent":{"id":"whipcode"}}`, `{"agent":{"id":"somebody-elses"}}`}
	for i in 0 ..< 500 {
		x := fmt.tprintf(`,"title":"Session %d","titleSource":%d`, i, i % 5 + 1)
		if i % 3 == 0 do x = fmt.tprintf(`%s,"agentSessionID":"conv-%d"`, x, i)
		if i % 7 == 0 do x = fmt.tprintf(`%s,"pinned":true`, x)
		if i % 11 == 0 do x = fmt.tprintf(`%s,"archivedAt":1756218000000`, x)
		if i % 13 == 1 do x = fmt.tprintf(`%s,"parent":"s-%d"`, x, i - 1)
		append(&ss, d1t_session(fmt.tprintf("s-%d", i), kinds[i % len(kinds)], x))
	}
	d1t_write(fmt.tprintf("%s/state.json", dir), d1t_state(ss[:]))
	d1t_compare(t, dir, false)
	if real := os.get_env("DIRI1_COMPARE_DIR", context.temp_allocator); len(real) > 0 do d1t_compare(t, real, true)
}

// ── In the daemon ────────────────────────────────────────────────────────────

// A custom agent quits: the same tab goes on as a login shell, and a missing folder opens a shell.
@(test)
test_d1_agent_quitting_leaves_the_shell :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	dir := d1t_dir("daemon")
	defer os.remove_all(dir)
	d1t_exec(fmt.tprintf("%s/agent", dir), "#!/bin/sh\necho \"agent got $*\"\n")
	g_dterm_client_watch = false
	g_dterm_quitting = false
	sock := fmt.tprintf("%s/d.sock", dir)
	testing.expect(t, dterm_service_start(sock, fmt.tprintf("%s/state.json", dir)))
	defer dterm_service_stop(true)
	l := D1_Launch{sid = "s", bin = fmt.tprintf("%s/agent", dir), name = "Mine", rargs = {"open", "c1"}}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"project":"","title":"x","ts":1,"d1":`)
	d1_launch_write(&sb, &l)
	strings.write_byte(&sb, '}')
	run :: proc(sock, id: string, agent: Tui_Agent_Kind, cwd, meta, want: string) -> (ok: bool, ended: bool, text: string) {
		ts := term_session_create(100, 30, true)
		defer term_session_destroy(ts)
		if !dterm_client_attach(ts, dterm_sock_path(sock, context.temp_allocator), id, agent, cwd, "", meta) do return
		echoed := false
		start := time.tick_now()
		for time.duration_milliseconds(time.tick_since(start)) < 15_000 {
			_ = dterm_client_poll(ts, 0)
			text = dterm_plain_text(ts, context.temp_allocator)
			if !echoed && strings.contains(text, want) && ts.agent_kind == .Shell {
				echoed = true
				term_write_str(ts, "echo still-$((40+2))\n")
			}
			if strings.contains(text, "still-42") do return true, ts.exited, text
			time.sleep(5 * time.Millisecond)
		}
		return false, ts.exited, text
	}
	ok, ended, text := run(sock, "d1t1", .Generic, dir, strings.to_string(sb), "agent got open c1")
	testing.expectf(t, ok && !ended, "shell after the agent: %s", strings.trim_space(text))
	ok, ended, text = run(sock, "d1t2", .Codex, fmt.tprintf("%s/gone", dir), strings.to_string(sb), "no longer exists")
	testing.expectf(t, ok && !ended, "shell for a missing folder: %s", text)
}

// For tests that touch state the whole app shares: HOME, the daemon's terminals, the collapsed list.
test_app_wide_lock :: proc() {sync.mutex_lock(&g_dterm_test_mu)}
test_app_wide_unlock :: proc() {sync.mutex_unlock(&g_dterm_test_mu)}
