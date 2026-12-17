package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The first launch over the files of an Odin that imported before and kept no list
// (diri1_earlier.odin). layout.json, ui-state.json and terms/index.json are what the build before
// this one (adef3bf68) wrote for these sessions, with only the folder changed: it opened s2, opened
// and closed s4, and settled s3.

@(private = "file")
de_write :: proc(path, body: string) {
	_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(private = "file")
de_session :: proc(n: int, kind, title, extra: string) -> string {
	return fmt.tprintf(`{{"id":"s%d","kind":{{"%s":{{}}}},"cwd":"/w/app","projectID":"p1","title":"%s","titleSource":2,"status":{{"idle":{{}}}},"createdAt":1756217000000,"updatedAt":%d%s}}`, n, kind, title, 1756218300000 - n * 1000, extra)
}

@(private = "file")
de_id :: proc(n: int) -> string {return fmt.tprintf("%08d-1111-4111-8111-111111111111", n)}

@(private = "file")
DE_LAYOUT :: `{"version":1,"sidebar_open":true,"splits":[],"active":{"pane":{"k":"term","agent":"Claude","cwd":"/w/app","project":"/w/app","title":"Two","resume":"00000002-1111-4111-8111-111111111111","dt":"dtbebc5681b51fb6bb","ts":1756218298}}}`
@(private = "file")
DE_UI :: `{"version":1,"threads":{"d1-3":{"last_viewed_at":0,"settled_at":1796914928}}}`
@(private = "file")
DE_TERMS :: `{"version":1,"boot":1794964559,"terms":[{"id":"dtbebc5681b51fb6bb","agent":"Claude","cwd":"/w/app","launch_cwd":"/w/app","resume":"00000002-1111-4111-8111-111111111111","meta":"{\"project\":\"/w/app\",\"title\":\"Two\",\"ts\":1756218298}","created":1796914920,"closed":false,"ended":false},{"id":"dt27be317c13b9041f","agent":"Claude","cwd":"/w/app","launch_cwd":"/w/app","resume":"00000004-1111-4111-8111-111111111111","meta":"{\"project\":\"/w/app\",\"title\":\"Four\",\"ts\":1756218296}","created":1796914928,"closed":true,"ended":false}]}`
@(private = "file")
DE_MARKER :: `{"version":1,"prefs":true,"layout":true,"window":true,"titles":{"r:00000001-1111-4111-8111-111111111111":"One"}}`

@(test)
test_d1_earlier_import_is_taken_over :: proc(t: ^testing.T) {
	dir := fmt.tprintf(TEST_TMP + "/d1e-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	one, odin := fmt.tprintf("%s/one", dir), fmt.tprintf("%s/odin", dir)
	id :: proc(n: int) -> string {return fmt.tprintf(`,"agentSessionID":"%s"`, de_id(n))}
	ss := [?]string{
		de_session(1, "claudeCode", "One", id(1)),
		de_session(2, "claudeCode", "Two", id(2)),
		de_session(3, "codex", "Three", `,"agentSessionID":"th-3"`),
		de_session(4, "claudeCode", "Four", id(4)),
		de_session(5, "claudeCode", "Five", strings.concatenate({id(5), `,"parent":"s2"`}, context.temp_allocator)),
		de_session(6, "shell", "zsh", ""),
		de_session(7, "claudeCode", "Seven", id(7)),
		de_session(8, "claudeCode", "Eight", id(8)),
		de_session(9, "claudeCode", "Nine", strings.concatenate({id(9), `,"archivedAt":1756218300000`}, context.temp_allocator)),
		de_session(10, "claudeCode", "Ten", id(10)),
	}
	de_write(fmt.tprintf("%s/state.json", one), fmt.tprintf(`{{"version":1,"projects":[{{"id":"p1","root":"/w/app","name":"app"}}],"sessions":[%s]}}`, strings.join(ss[:], ",", context.temp_allocator)))
	de_write(fmt.tprintf("%s/layout.json", odin), DE_LAYOUT)
	de_write(fmt.tprintf("%s/ui-state.json", odin), DE_UI)
	de_write(fmt.tprintf("%s/terms/index.json", odin), DE_TERMS)
	de_write(fmt.tprintf("%s/diri1_import.json", odin), DE_MARKER)
	// s7 and s10 went on as chats that were closed; s10 was used in 1.0 after that.
	de_write(fmt.tprintf("%s/journal/closed.jsonl", odin), strings.concatenate({
		`{"r":"c","th":"t-7","ts":1796000000,"state":{"threads":[{"id":"t-7","claude_sid":"`, de_id(7), `"}]}}`, "\n",
		`{"r":"c","th":"t-10","ts":1700000000,"state":{"threads":[{"id":"t-10","claude_sid":"`, de_id(10), `"}]}}`, "\n"}, context.temp_allocator))

	a := new(App_State)
	defer {
		for ts in a.terms do if ts != nil do term_session_destroy(ts)
		d1_rows_destroy(&a.d1_rows)
		for k in a.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(a.ui_view.entries)
		delete(a.client.state.threads)
		free(a)
	}
	a.active_agent, a.prev_active_agent = -1, -1
	a.prefs_synced_once, a.notes_hydrated = true, true
	a.client.has_state = true
	a.client.state.threads = make([dynamic]Store_Thread)
	append(&a.client.state.threads, Store_Thread{id = "t-8", claude_sid = de_id(8)}) // s8 goes on as a chat

	found := d1_earlier_find(odin)
	testing.expect(t, found.ran, "an earlier import is noticed")
	testing.expect_value(t, len(found.open), 1)
	testing.expect_value(t, len(found.shut), 1)
	ui, _ := store_open(.Ui_State, fmt.tprintf("%s/ui-state.json", odin))
	ui_view_from_json(&a.ui_view, ui)
	layout, _ := store_open(.Layout, fmt.tprintf("%s/layout.json", odin))
	layout_restore(a, layout)
	testing.expect_value(t, a.agent_count, 1)
	two := strings.clone(agent_id(&a.agents[0]), context.temp_allocator)

	scan := diri1_scan_dir(one)
	defer diri1_scan_destroy(&scan)
	d1_earlier_read(&scan, found, odin)
	_ = apply_diri1_migration_scan(a, &scan)
	ui_imported_clear(a)

	row :: proc(a: ^App_State, n: int) -> ^Agent_Thread {
		i := find_agent_idx_by_id(a, d1_row_id(d1_sid_hash(fmt.tprintf("s%d", n))))
		return i < 0 ? nil : &a.agents[i]
	}
	for n in ([?]int{1, 3, 5, 6, 9, 10}) do testing.expectf(t, row(a, n) != nil, "s%d has its row", n)
	testing.expect(t, row(a, 2) == nil, "s2 already has one")
	testing.expect(t, row(a, 4) == nil, "s4 was closed")
	testing.expect(t, row(a, 7) == nil, "s7 went on as a chat that was closed")
	testing.expect(t, row(a, 8) == nil, "s8 is a chat now")
	testing.expect_value(t, a.agent_count, 7)
	if r := row(a, 5); r != nil do testing.expect_value(t, string(r.parent_id_buf[:r.parent_id_len]), two)
	v := a.ui_view.entries[d1_row_id(d1_sid_hash("s3"))]
	testing.expect_value(t, v.settled_at, 1796914928)
	for k in a.ui_view.entries do testing.expect(t, !strings.has_prefix(k, "d1-"), "no old number is left")
	if _, ok := a.ui_view.entries[d1_row_id(d1_sid_hash("s1"))]; ok do testing.expect(t, false, "s1 was not settled")

	// Again, and without the evidence: nothing returns.
	again := diri1_scan_dir(one)
	defer diri1_scan_destroy(&again)
	testing.expect_value(t, apply_diri1_migration_scan(a, &again), 0)
	testing.expect_value(t, a.agent_count, 7)

	// With the list written, or on a Mac that never had the earlier build, there is nothing to take over.
	de_write(fmt.tprintf("%s/diri1_rows.json", odin), "{}")
	testing.expect(t, !d1_earlier_find(odin).ran, "only once")
	testing.expect(t, !d1_earlier_find(fmt.tprintf("%s/none", dir)).ran, "new here")
	for s in found.open do delete(s)
	for s in found.shut do delete(s)
	delete(found.open)
	delete(found.shut)
}

@(test)
test_d1_session_on_an_unusable_host_says_so :: proc(t: ^testing.T) {
	dir := fmt.tprintf(TEST_TMP + "/d1h-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	de_write(fmt.tprintf("%s/hosts.json", dir), `{"hosts":[{"id":"h1","name":"box","ssh":"-oProxyCommand=x box"}]}`)
	ss := [?]string{
		de_session(1, "claudeCode", "One", fmt.tprintf(`,"host":"h1","agentSessionID":"%s"`, de_id(1))),
		de_session(2, "shell", "zsh", `,"host":"two words"`),
	}
	de_write(fmt.tprintf("%s/state.json", dir), fmt.tprintf(`{{"version":1,"projects":[],"sessions":[%s]}}`, strings.join(ss[:], ",", context.temp_allocator)))
	scan := diri1_scan_dir(dir)
	defer diri1_scan_destroy(&scan)
	testing.expect_value(t, len(scan.sessions), 2)

	a := new(App_State)
	defer {
		d1_rows_destroy(&a.d1_rows)
		free(a)
	}
	a.active_agent, a.prev_active_agent = -1, -1
	a.prefs_synced_once, a.notes_hydrated = true, true
	testing.expect_value(t, apply_diri1_migration_scan(a, &scan), 2)
	testing.expect_value(t, a.agent_count, 2)
	for i in 0 ..< a.agent_count {
		r := &a.agents[i]
		testing.expect(t, !remote_agent_is(r), "no connection is tried")
		l, project, ok := d1_launch_from_meta(dterm_row_meta(a, r))
		testing.expect(t, ok, "the launch is recorded")
		p, use := d1_launch_plan(r.term_agent, string(r.term_resume_buf[:r.term_resume_len]), "/w/app", project, &l, TEST_TMP, "/bin/zsh")
		testing.expect(t, use && !p.runs && p.agent == .Shell, "a shell, not the agent")
		testing.expect_value(t, p.cwd, TEST_TMP)
		testing.expectf(t, strings.contains(p.note, "Diri can't connect to its address: "), "%s", p.note)
		claude := r.term_agent == .Claude
		testing.expect_value(t, strings.contains(p.note, "-oProxyCommand=x box"), claude)
		testing.expect_value(t, strings.contains(p.note, fmt.tprintf("On that machine, run: cd /w/app && claude --resume %s", de_id(1))), claude)
	}
}

// The row, its terminal and the agent in it are one session, so what the agent opens nests under it,
// and the row is the terminal 1.0 still runs when it does (d1_holder.odin).
@(test)
test_d1_row_is_a_full_session :: proc(t: ^testing.T) {
	a := new(App_State)
	defer {
		d1_rows_destroy(&a.d1_rows)
		free(a)
	}
	a.active_agent, a.prev_active_agent = -1, -1
	a.prefs_synced_once, a.notes_hydrated = true, true
	scan := Diri1_Migration_Scan{found_diri1_dir = true}
	defer diri1_scan_destroy(&scan)
	add :: proc(scan: ^Diri1_Migration_Scan, sid, parent, host: string) {
		append(&scan.sessions, Diri1_Migrated_Session{
			source_id = strings.clone(sid), parent = strings.clone(parent), host = strings.clone(host), title = strings.clone(sid), agent = .Claude,
			project_path = strings.clone("/w/app"), cwd = strings.clone("/w/app"), resume_id = strings.clone(fmt.tprintf("conv-%s", sid)), updated_unix = 5,
		})
	}
	add(&scan, "s-top", "", "")
	add(&scan, "s-kid", "s-top", "")
	_ = apply_diri1_migration_scan(a, &scan)
	top, kid := find_agent_idx_by_id(a, d1_row_id(d1_sid_hash("s-top"))), find_agent_idx_by_id(a, d1_row_id(d1_sid_hash("s-kid")))
	if !testing.expect(t, top >= 0 && kid >= 0) do return
	id := agent_id(&a.agents[top])
	testing.expect(t, term_row_is_dterm_id(id) && term_id_is_terminal(id), id)
	testing.expect_value(t, string(a.agents[top].d1_sid_buf[:a.agents[top].d1_sid_len]), "s-top")
	parent := d1_parent_from_meta(dterm_row_meta(a, &a.agents[kid]))
	defer delete(parent)
	testing.expect_value(t, parent, id)

	i := a.agent_count // the chat it opened
	a.agents[i] = Agent_Thread{kind = .Chat, group = a.agents[top].group, term_slot = -1, browser_slot = -1, note_slot = -1, sort_ts = 6}
	a.agents[i].id_len = copy(a.agents[i].id_buf[:], "t-1")
	a.agents[i].parent_id_len = copy(a.agents[i].parent_id_buf[:], id)
	a.agent_count += 1
	sbg_rebuild(a, 10)
	for want, k in ([3]int{0, 1, 1}) {
		idx, d := ([3]int{top, kid, i})[k], -1
		for j in 0 ..< a.sbg.count do if int(a.sbg.items[j].idx) == idx do d = int(a.sbg.items[j].depth)
		testing.expect_value(t, d, want)
	}
}
