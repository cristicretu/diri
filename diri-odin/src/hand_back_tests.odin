#+build darwin
package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Going back to Diri 1.0 and coming again (hand_back.odin), on made-up folders.

@(private = "file")
hbt_dir :: proc(name: string) -> string {
	d := fmt.tprintf("/private/tmp/hbt-%s-%d", name, os.get_pid())
	_ = os.remove_all(d)
	_ = os.make_directory_all(d)
	return d
}

@(private = "file")
hbt_write :: proc(path, body: string) {
	_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

HBC1 :: "aaaaaaaa-1111-4111-8111-000000000001"
HBC2 :: "aaaaaaaa-1111-4111-8111-000000000002"
HBC3 :: "aaaaaaaa-1111-4111-8111-000000000003"
HBC4 :: "aaaaaaaa-1111-4111-8111-000000000004"
HBC5 :: "aaaaaaaa-1111-4111-8111-000000000005"

@(private = "file")
hbt_sessions :: proc(body: string) -> map[string]json.Object {
	out := make(map[string]json.Object, allocator = context.temp_allocator)
	v, _ := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	root, _ := v.(json.Object)
	list, _ := root["sessions"].(json.Array)
	for e in list {
		o, _ := e.(json.Object)
		out[json_obj_str(o, "id", "")] = o
	}
	return out
}

@(test)
test_hand_back_lists_what_odin_ran :: proc(t: ^testing.T) {
	dir := hbt_dir("list")
	defer os.remove_all(dir)
	old := d1_term_id(d1_sid_hash("s-old")) // imported from 1.0, opened here, conversation moved on
	hbt_write(fmt.tprintf("%s/diri1_rows.json", dir), fmt.tprintf(`{{"version":1,"tabs":[],"rows":[
		{{"sid":"s-old","agent":"Claude","cwd":"/w/app","project":"/w/app","title":"Old one","was_title":"Old one","titled":true,"resume":"%s","ts":100,"opened":true,"pinned":true}},
		{{"sid":"s-idle","agent":"Claude","cwd":"/w/app","project":"/w/app","title":"Never opened","resume":"%s","ts":90}},
		{{"sid":"s-gone","agent":"Codex","cwd":"/w/app","project":"/w/app","title":"Agent quit","resume":"%s","ts":95,"opened":true}}]}}`, HBC1, HBC4, HBC5))
	hbt_write(fmt.tprintf("%s/terms/index.json", dir), fmt.tprintf(`{{"version":1,"terms":[
		{{"id":"%s","agent":"Claude","cwd":"/w/app","resume":"%s","meta":"{{\"project\":\"/w/app\",\"title\":\"Old one\",\"named\":true}}","created":100,"active_at":300}},
		{{"id":"dt00000000000000aa","agent":"Codex","cwd":"/w/app/sub","resume":"%s","meta":"{{\"project\":\"/w/app\",\"title\":\"New one\",\"named\":true}}","created":200,"active_at":250,"parent":"%s"}},
		{{"id":"dt00000000000000ab","agent":"Shell","cwd":"/w/app","resume":"","meta":"{{\"project\":\"/w/app\",\"title\":\"zsh\"}}","created":200}},
		{{"id":"dt00000000000000ac","agent":"Claude","cwd":"/w/app","resume":"%s","meta":"","created":200,"closed":true}},
		{{"id":"dt00000000000000ad","agent":"Shell","cwd":"/w/app","resume":"","meta":"","created":200,"ended":true}}]}}`, old, HBC2, HBC3, old, HBC4))
	hbt_write(fmt.tprintf("%s/ui-state.json", dir), `{"threads":{"dt00000000000000ab":{"settled_at":260}}}`)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	append(&st.groups, Store_Group{name = strings.clone("app"), path = strings.clone("/w/app")})
	append(&st.threads, Store_Thread{id = strings.clone("th1"), title = strings.clone("A chat"), last_provider = strings.clone("gemini"), gemini_sid = strings.clone("gem-session-1"), updated_at = 400, group_idx = 0, named = true})
	append(&st.threads, Store_Thread{id = strings.clone("th2"), title = strings.clone("Nothing sent"), last_provider = strings.clone("claude"), group_idx = 0})
	append(&st.threads, Store_Thread{id = strings.clone("th3"), title = strings.clone("Same conversation"), last_provider = strings.clone("claude"), claude_sid = strings.clone(HBC2), group_idx = 0})

	body, n := hand_back_json(dir, &st, {"sched_x"}, 5000)
	got := hbt_sessions(body)
	testing.expect_value(t, n, 5)
	testing.expect_value(t, len(got), 5)
	a := got[fmt.tprintf("odin-%s", old)]
	testing.expect_value(t, json_obj_str(a, "from", ""), "s-old")
	testing.expect_value(t, json_obj_str(a, "conversation", ""), HBC2)
	testing.expect_value(t, json_obj_str(a, "kind", ""), "claude-code")
	testing.expect_value(t, json_obj_bool(a, "pinned", false), true)
	testing.expect_value(t, json_obj_bool(a, "named", false), false) // its name is still 1.0's
	testing.expect_value(t, json_obj_i64(a, "updatedAt", 0), 300_000)
	b := got["odin-dt00000000000000aa"]
	testing.expect_value(t, json_obj_str(b, "parent", ""), "s-old")
	testing.expect_value(t, json_obj_str(b, "cwd", ""), "/w/app/sub")
	testing.expect_value(t, json_obj_str(b, "project", ""), "/w/app")
	testing.expect_value(t, json_obj_str(b, "title", ""), "New one")
	testing.expect_value(t, json_obj_bool(b, "named", false), true)
	testing.expect_value(t, json_obj_bool(got["odin-dt00000000000000ab"], "archived", false), true)
	g := got[fmt.tprintf("odin-%s", d1_term_id(d1_sid_hash("s-gone")))]
	testing.expect_value(t, json_obj_str(g, "conversation", ""), HBC5)
	c := got["odin-th1"]
	testing.expect_value(t, json_obj_str(c, "kind", ""), "gemini")
	testing.expect_value(t, json_obj_str(c, "conversation", ""), "gem-session-1")
	testing.expect(t, strings.contains(body, `"schedulesOff":["sched_x"]`))
}

@(test)
test_hand_back_row_is_not_imported_twice :: proc(t: ^testing.T) {
	dir := hbt_dir("rows")
	defer os.remove_all(dir)
	app := new(App_State)
	defer free(app)
	defer d1_rows_destroy(&app.d1_rows)
	app.d1_rows.loaded = true
	app.client.has_state = true
	defer {
		for &th in app.client.state.threads do store_thread_destroy(&th)
		delete(app.client.state.threads)
	}
	append(&app.client.state.threads, Store_Thread{id = strings.clone("th1"), archived = true})
	a := &app.agents[0]
	a.kind = .Terminal
	a.term_slot = -1
	a.id_len = copy(a.id_buf[:], "dt00000000000000aa")
	app.agent_count = 1

	rec :: proc(id, conv, status: string) -> string {
		return fmt.tprintf(`{{"id":"%s","kind":{{"claudeCode":{{}}}},"cwd":"/w/app","projectID":"p1","title":"T","titleSource":2,"agentSessionID":"%s","status":%s,"createdAt":1756217000000,"updatedAt":1756218200000}}`, id, conv, status)
	}
	waiting :: `{"exited":{"_0":{"reason":"external"}}}`
	ran :: `{"exited":{"_0":{"reason":"exited","code":0}}}`
	scan_of :: proc(app: ^App_State, dir: string, recs: ..string) {
		hbt_write(fmt.tprintf("%s/state.json", dir), fmt.tprintf(`{{"version":1,"projects":[{{"id":"p1","root":"/w/app","name":"app"}}],"sessions":[%s]}}`, strings.join(recs, ",", context.temp_allocator)))
		s := diri1_scan_dir(dir)
		defer diri1_scan_destroy(&s)
		_ = apply_diri1_migration_scan(app, &s)
	}
	term := rec("odin-dt00000000000000aa", HBC1, ran)
	// Before the daemon has said what is here, nothing is decided about them.
	app.d1_rows.path = "/nowhere"
	scan_of(app, dir, term)
	testing.expect_value(t, len(app.d1_rows.rows), 0)
	testing.expect(t, app.d1_rows.back_waits)
	app.d1_rows.path = ""
	scan_of(app, dir, term, rec("odin-th1", HBC2, waiting))
	testing.expect_value(t, app.agent_count, 1) // both are here already
	// The chat was then continued in 1.0: its terminal takes its place, once.
	scan_of(app, dir, term, rec("odin-th1", HBC3, ran))
	scan_of(app, dir, term, rec("odin-th1", HBC3, ran))
	testing.expect_value(t, app.agent_count, 2)
	i := find_agent_idx_by_id(app, d1_row_id(d1_sid_hash("odin-th1")))
	testing.expect(t, i >= 0)
	if i >= 0 do testing.expect_value(t, string(app.agents[i].term_resume_buf[:app.agents[i].term_resume_len]), HBC3)
	// One that Odin no longer has comes in like any other.
	scan_of(app, dir, term, rec("odin-th1", HBC3, ran), rec("odin-dt00000000000000ff", HBC4, ran))
	testing.expect_value(t, app.agent_count, 3)
}

@(test)
test_codex_conversation_is_read_from_its_open_file :: proc(t: ^testing.T) {
	testing.expect_value(t, codex_rollout_id("/h/.codex/sessions/2026/12/11/rollout-2026-12-11T09-00-00-" + HBC1 + ".jsonl"), HBC1)
	testing.expect_value(t, codex_rollout_id("/h/.codex/sessions/rollout-1.jsonl"), "")
	testing.expect_value(t, codex_rollout_id("/h/notes-" + HBC1 + ".jsonl"), "")

	dir := hbt_dir("codex")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/rollout-2026-12-11T09-00-00-%s.jsonl", dir, HBC2)
	argv := []cstring{"/bin/sh", "-c", strings.clone_to_cstring(fmt.tprintf(`exec 7>>'%s'; echo ready; read x`, path), context.temp_allocator), nil}
	pid, fd: i32 = -1, -1
	if diri_pty_spawn(raw_data(argv), strings.clone_to_cstring(dir, context.temp_allocator), 80, 24, &pid, &fd) != 0 {
		testing.fail_now(t, "no process")
	}
	defer {
		_ = posix.close(posix.FD(fd)) // first: an exiting process waits for its terminal to drain
		_ = posix.kill(posix.pid_t(pid), .SIGKILL)
		_ = posix.waitpid(posix.pid_t(pid), nil, {})
	}
	pfd := posix.pollfd{fd = posix.FD(fd), events = {.IN}}
	_ = posix.poll(&pfd, 1, 5000)
	testing.expect_value(t, tc_conversation(.Codex, pid, ""), HBC2)
	hbt_write(fmt.tprintf("%s/sessions/%d.json", dir, pid), fmt.tprintf(`{{"pid":%d,"sessionId":"%s"}}`, pid, HBC3))
	testing.expect_value(t, tc_conversation(.Claude, pid, dir), HBC3)
	testing.expect_value(t, tc_conversation(.Shell, pid, dir), "")
}
