package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Terminals as sessions (dterm_family.odin, term_family.odin, term_family_app.odin,
// term_inject.odin, term_live_turn.odin). The whole path with a daemon and a fake agent:
// scripts/term_family_e2e.py.

@(private = "file")
strs :: proc(argv: []cstring) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for a in argv do if a != nil do append(&out, string(a))
	return out[:]
}

@(private = "file")
has :: proc(list: []string, v: string) -> bool {
	for s in list do if s == v do return true
	return false
}

@(test)
test_term_inject_argv_and_retry :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	term_inject_set_owner(ts, "dt0123456789abcdef", "/x/d.sock")
	full := term_inject_argv(ts, .Codex, {"/bin/codex", "resume", "019a"})
	testing.expect(t, full[len(full) - 1] == nil, "nil-terminated")
	a := strs(full)
	testing.expect_value(t, a[0], "/usr/bin/env")
	testing.expect(t, has(a, "DIRI_SESSION_ID=dt0123456789abcdef") && has(a, "DIRI_SOCKET=/x/d.sock"))
	at := -1
	for s, i in a do if s == "/bin/codex" do at = i
	testing.expect(t, at > 0 && a[at + 1] == "resume" && a[at + 2] == "019a", "the agent's own arguments stay first")
	testing.expect(t, has(a, "-c"), "Diri's tools")
	testing.expect(t, ts.inj.injected)

	// A plain shell keeps its arguments; it only learns which terminal it is in.
	sh := strs(term_inject_argv(ts, .Shell, {"/bin/zsh", "-l"}))
	testing.expect(t, sh[len(sh) - 2] == "/bin/zsh" && sh[len(sh) - 1] == "-l" && !has(sh, "-c"))
	testing.expect(t, !ts.inj.injected)

	inj := Term_Inject_State{injected = true}
	testing.expect(t, term_inject_should_retry(inj, 1, 0.4), "unknown option")
	testing.expect(t, term_inject_should_retry(inj, 2, 0.4))
	testing.expect(t, !term_inject_should_retry(inj, 0, 0.4), "a clean exit")
	testing.expect(t, !term_inject_should_retry(inj, 130, 0.4), "^C")
	testing.expect(t, !term_inject_should_retry(inj, 127, 0.4), "not installed")
	testing.expect(t, !term_inject_should_retry(inj, 1, 60), "it ran for a while")
	inj.typed = true
	testing.expect(t, !term_inject_should_retry(inj, 1, 0.4), "someone used it")
	testing.expect(t, !term_inject_should_retry({}, 1, 0.4), "nothing was added")
}

@(private = "file")
prompt_of :: proc(s: string, draft := 0) -> Fam_Prompt {
	ts := term_session_create(60, 16)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)s)
	return fam_prompt_state(ts, draft)
}

@(test)
test_fam_prompt_state :: proc(t: ^testing.T) {
	testing.expect_value(t, prompt_of("hello\r\n"), Fam_Prompt.None)
	testing.expect_value(t, prompt_of("────\r\n❯ \r\n────"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("❯ \x1b[2mTry \"fix it\"\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("❯ \x1b[7mT\x1b[0;2mry it\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("› \x1b[38;2;120;120;120mAsk Codex\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("› \x1b[38;2;120;120;120mAsk Codex\x1b[0m", 3), Fam_Prompt.Draft)
	testing.expect_value(t, prompt_of("────\r\n❯\u00a0\r\n────"), Fam_Prompt.Empty) // Claude 2.1.345
	testing.expect_value(t, prompt_of("❯\u00a0\x1b[2mTry \"fix it\"\x1b[0m"), Fam_Prompt.Empty)
	testing.expect_value(t, prompt_of("❯\u00a0half a thought"), Fam_Prompt.Draft)
	testing.expect_value(t, prompt_of("❯ half a thought"), Fam_Prompt.Draft)
	testing.expect_value(t, prompt_of("Do you want to proceed?\r\n❯ 1. Yes\r\n  2. No"), Fam_Prompt.Menu)
	testing.expect_value(t, prompt_of("❯ 2. No"), Fam_Prompt.Menu)
	testing.expect_value(t, prompt_of("❯ old message\r\nanswer\r\n❯ "), Fam_Prompt.Empty) // the last one counts
}

@(test)
test_fam_input_and_messages :: proc(t: ^testing.T) {
	testing.expect(t, fam_input_submits("\r") && fam_input_submits("ls\r"))
	testing.expect(t, !fam_input_submits("\x1b[200~a\rb\x1b[201~"), "a pasted line break isn't Return")
	testing.expect(t, fam_input_submits("\x1b[200~a\rb\x1b[201~\r"))
	testing.expect_value(t, fam_draft_after(0, "héy"), 3)
	testing.expect_value(t, fam_draft_after(3, "\x7f"), 2)
	testing.expect_value(t, fam_draft_after(3, "\x15"), 0)
	testing.expect_value(t, fam_draft_after(3, "\x1b[C"), 3)
	testing.expect_value(t, fam_draft_after(0, "\x1b[200~x\x1b[201~"), 1)
	testing.expect_value(t, fam_clean_message("a\x1b[201~\x03b\r\nc\td "), "a[201~b\nc\td")
	long := fam_clean_message(strings.repeat("é", FAM_MESSAGE_MAX, context.temp_allocator))
	testing.expect(t, len(long) < FAM_MESSAGE_MAX + 80 && strings.contains(long, "diri_read_session"))
	testing.expect_value(t, fam_frame_message(.Message, "Fix it", "dt1", "hi"), "Message from \"Fix it\" (Diri session dt1):\n\nhi")
	testing.expect_value(t, fam_frame_message(.Message, "", "", "hi"), "hi")
}

@(test)
test_live_turn_rules :: proc(t: ^testing.T) {
	claude :: proc(title: string, lines: ..string) -> Manifest_State {
		o, _ := term_evaluate_manifest(.Claude, lines, title, 0, false, 1)
		return o.state
	}
	codex :: proc(title: string, lines: ..string) -> Manifest_State {
		o, _ := term_evaluate_manifest(.Codex, lines, title, 0, false, 1)
		return o.state
	}
	testing.expect_value(t, claude("✳ Project", "✻ Thinking… (12s · esc to interrupt)", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("✳ Project", "· Running tests…", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "done", "────", "❯ ", "────", "  ⏵⏵ accept edits on · esc to interrupt"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "✻ Waiting for 2 background agents to finish", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("my name", "✻ Worked for 3s · 1 MCP task still", "  running", "────", "❯ ", "────"), Manifest_State.Working)
	testing.expect_value(t, claude("◐ Project", "────", "❯ ", "────"), Manifest_State.Working)
	// The same lines left in the transcript once the work is done (they flapped a row between
	// working and finished as the panel under the prompt changed height).
	testing.expect_value(t, claude("✳ Project", "✻ Waiting for 1 background agent to finish", "⏺ Agent \"Fix\" finished", "※ Update installed", "────", "❯ ", "────", "  4 shells · 1 agent"), Manifest_State.Idle)
	testing.expect_value(t, claude("✳ Project", "✻ Worked for 3s · 1 MCP task still running", "⏺ Done.", "────", "❯ ", "────"), Manifest_State.Idle)
	testing.expect_value(t, claude("my name", "✻ Waiting for 2 background agents to finish", "  ⎿  Tip: press ctrl+b", "────", "❯ ", "────"), Manifest_State.Working)
	// Finished turns and ordinary text are not work.
	testing.expect_value(t, claude("✳ Project", "✻ Worked for 12s", "────", "❯ ", "────"), Manifest_State.Idle)
	testing.expect_value(t, claude("✳ Project", "* a list item… with more", "────", "❯ ", "────", "  ⏵⏵ accept edits on"), Manifest_State.Idle)
	testing.expect_value(t, codex("my name", "• Working (3s • esc to interrupt)", "› "), Manifest_State.Working)
	testing.expect_value(t, codex("⠋ stale", "─ Worked for 12s ────────", "answer", "› "), Manifest_State.Idle)
}

// ── Rows ─────────────────────────────────────────────────────────────────────

fam_app_make :: proc() -> ^App_State {
	app := new(App_State)
	app.locale = .EN
	app.sidebar_open = true
	app.sidebar_width = 260
	app.group_count = 2
	for name, g in ([2]string{"atlas", "website"}) {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], name)
		app.groups[g].path_len = copy(app.groups[g].path_buf[:], fmt.tprintf("/repo/%s", name))
	}
	app.active_agent = -1
	app.prev_active_agent = -1
	app.layout_store.restored = true
	return app
}

fam_app_free :: proc(app: ^App_State) {
	d1_rows_destroy(&app.d1_rows)
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(private = "file")
row :: proc(app: ^App_State, id, parent, title: string, kind: Session_Kind, ts: i64, group := 0) -> int {
	i := app.agent_count
	app.agents[i] = Agent_Thread{data = session_data_empty(kind), group = group, sort_ts = ts}
	a := &app.agents[i]
	a.id_len = copy(a.id_buf[:], id)
	a.parent_id_len = copy(a.parent_id_buf[:], parent)
	a.title_len = copy(a.title_buf[:], title)
	if kind == .Terminal {
		row_terminal(a).agent = .Claude
		row_terminal(a).dterm_id_len = copy(row_terminal(a).dterm_id_buf[:], id)
	}
	app.agent_count += 1
	return i
}

P1 :: "dt00000000000000a1"
C1 :: "dt00000000000000b1"

@(private = "file")
depth_of :: proc(app: ^App_State, idx: int) -> int {
	for k in 0 ..< app.sbg.count do if int(app.sbg.items[k].idx) == idx do return int(app.sbg.items[k].depth)
	return -1
}

@(test)
test_fam_app_applies_the_terminal_list :: proc(t: ^testing.T) {
	app := fam_app_make()
	defer fam_app_free(app)
	row(app, P1, "", "Old title", .Terminal, 100)
	row(app, "t-1", P1, "Chat", .Chat, 100)
	line := `{"ev":"terms","terms":[` +
		`{"id":"` + P1 + `","agent":"Claude","cwd":"/repo/atlas","resume":"","parent":"","program":"Claude","title":"Port the parser","project":"/repo/atlas","status":"working","active_at":5000,"created":1,"busy":true,"queued":0},` +
		`{"id":"` + C1 + `","agent":"Claude","cwd":"/repo/atlas","resume":"","parent":"` + P1 + `","program":"Claude","title":"Write the tests","project":"/repo/atlas","status":"needs_input","active_at":4000,"created":1,"busy":false,"queued":0}` +
		`],"closed":[]}`
	fam_app_apply(app, line)
	testing.expect_value(t, app.agent_count, 3)
	p, c := dterm_agent_index(app, P1), dterm_agent_index(app, C1)
	if !testing.expect(t, p >= 0 && c >= 0) do return
	testing.expect_value(t, app.agents[p].sort_ts, i64(5000))
	testing.expect(t, row_working(&app.agents[p]))
	testing.expect(t, app.agents[c].needs_attention)
	testing.expect_value(t, agent_id(&app.agents[c]), C1)
	testing.expect_value(t, agent_parent_id_for_test(&app.agents[c]), P1)
	sbg_rebuild(app, 6000)
	testing.expect_value(t, depth_of(app, p), 0)
	testing.expect_value(t, depth_of(app, c), 1)
	testing.expect_value(t, depth_of(app, find_agent_idx_by_id(app, "t-1")), 1)

	// A row closed here isn't brought back by a list sent before the daemon heard about it.
	close_session_at(app, c, false)
	fam_app_apply(app, line)
	testing.expect(t, dterm_agent_index(app, C1) < 0)
	// Closed by an agent: the row goes, its children move up.
	fam_app_apply(app, `{"ev":"terms","terms":[],"closed":["` + P1 + `"]}`)
	testing.expect(t, dterm_agent_index(app, P1) < 0)
	sbg_rebuild(app, 6000)
	testing.expect_value(t, depth_of(app, find_agent_idx_by_id(app, "t-1")), 0)
}

agent_parent_id_for_test :: proc(a: ^Agent_Thread) -> string {return string(a.parent_id_buf[:a.parent_id_len])}

@(test)
test_fam_settled_parent_takes_quiet_children :: proc(t: ^testing.T) {
	app := fam_app_make()
	defer fam_app_free(app)
	now := diri_now_unix()
	p := row(app, P1, "", "Port the parser", .Terminal, now - 100)
	c := row(app, C1, P1, "Write the tests", .Terminal, now - 50)
	g := row(app, "t-2", C1, "Fixtures", .Chat, now - 20)
	app.notes_hydrated = true
	sbg_rebuild(app, now)
	testing.expect(t, depth_of(app, p) == 0 && depth_of(app, c) == 1 && depth_of(app, g) == 2)
	sbg_settle(app, p)
	sbg_rebuild(app, now)
	testing.expect_value(t, app.sbg.section[p], Sbg_Section.Settled)
	testing.expect(t, depth_of(app, c) == 1 && depth_of(app, g) == 2, "quiet helpers are put away with it")
	app.agents[g].turn = .Working
	sbg_rebuild(app, now)
	testing.expect(t, depth_of(app, c) == 0 && depth_of(app, g) == 1, "a working one stays listed, under its own parent")
	app.agents[g].turn = .Idle
	app.agents[c].needs_attention = true
	sbg_rebuild(app, now)
	testing.expect_value(t, depth_of(app, c), 0)
	app.agents[c].needs_attention = false
	app.agents[c].sort_ts = now + 60 // finished a turn since
	sbg_rebuild(app, now)
	testing.expect(t, depth_of(app, c) == 0 && app.sbg.section[c] == .Active)
	sbg_unsettle(app, p)
	sbg_rebuild(app, now)
	testing.expect_value(t, depth_of(app, c), 1)
}

@(test)
test_term_row_ids :: proc(t: ^testing.T) {
	a := new(Agent_Thread)
	defer free(a)
	id := strings.clone(term_row_new_id(a), context.temp_allocator)
	testing.expect(t, term_row_is_dterm_id(id))
	testing.expect_value(t, agent_id(a), id)
	for bad in ([]string{"", "term-3", "dt123", "dt00000000000000AA", "note-0123456789abcd"}) do testing.expect(t, !term_row_is_dterm_id(bad), bad)
}

// ── Sidebar state from before terminals had their own ids ────────────────────
//
// Both files as the build before this one wrote them (adef3bf68): a split of rows d and b came up
// first (term-1, term-2), then a, c, e in the daemon's order (term-3..5), then three sessions from
// 1.0 (d1-6..8). Rows a and b and session s2 were settled, e snoozed.

@(private = "file")
OLD_TERMS :: `{"version":1,"terms":[{"id":"dt000000000000000a"},{"id":"dt000000000000000b"},{"id":"dt00000000000000ff","closed":true},{"id":"dt000000000000000c"},{"id":"dt000000000000000d"},{"id":"dt000000000000000e"}]}`

@(private = "file")
OLD_LAYOUT :: `{"version":1,"sidebar_open":false,"splits":[{"focused":0,"panes":[{"k":"term","agent":"Shell","cwd":"/repo","project":"/repo","title":"row d","dt":"dt000000000000000d","ts":5},{"k":"term","agent":"Shell","cwd":"/repo","project":"/repo","title":"row b","dt":"dt000000000000000b","ts":5}],"tree":{"d":"row","r":0.4000,"a":{"p":0},"b":{"p":1}}}],"active":{"split":0}}`

@(private = "file")
OLD_UI :: `{"version":1,"threads":{"term-5":{"last_viewed_at":0,"snoozed_until":4000000000,"snoozed_at":1796914520},"term-3":{"last_viewed_at":0,"settled_at":1796914520},"term-2":{"last_viewed_at":0,"settled_at":1796914520},"d1-7":{"last_viewed_at":0,"settled_at":1796914520}}}`

// One launch over the files in `dir`: the saved layout, the daemon's terminals in its order, the 1.0 scan.
@(private = "file")
old_ids_launch :: proc(t: ^testing.T, dir: string, layout_first: bool) -> ^App_State {
	app := fam_app_make()
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], "/repo")
	app.notes_hydrated = true
	app.split_vis.resizing_div = -1
	layout_path, ui_path := fmt.tprintf("%s/layout.json", dir), fmt.tprintf("%s/ui-state.json", dir)
	layout, ui: json.Object
	if layout_first do layout, _ = store_open(.Layout, layout_path)
	ui, _ = store_open(.Ui_State, ui_path)
	if !layout_first do layout, _ = store_open(.Layout, layout_path)
	for k in ui["threads"].(json.Object) do testing.expect(t, term_row_is_dterm_id(k), k) // before any row is made
	ui_view_from_json(&app.ui_view, ui)
	layout_restore(app, layout)
	for k in ([]string{"a", "b", "c", "d", "e"}) { // dterm_client_sync_rows
		id := fmt.tprintf("dt000000000000000%s", k)
		if dterm_agent_index(app, id) >= 0 do continue
		row := make(json.Object, allocator = context.temp_allocator)
		for p in ([][2]string{{"agent", "Shell"}, {"cwd", "/repo"}, {"project", "/repo"}, {"title", fmt.tprintf("row %s", k)}, {"dt", id}}) do row[p[0]] = json.String(p[1])
		row["ts"] = json.Integer(5)
		_ = layout_make_terminal(app, row)
	}
	scan := Diri1_Migration_Scan{found_diri1_dir = true}
	for k in ([]string{"s1", "s2", "s3"}) {
		append(&scan.sessions, Diri1_Migrated_Session{
			source_id = strings.clone(k), project_path = strings.clone("/repo"), project_name = strings.clone("atlas"), cwd = strings.clone("/repo"),
			title = strings.clone(k), agent = .Claude, resume_id = strings.clone(fmt.tprintf("conv-%s", k)), updated_unix = 5,
		})
	}
	scan.earlier.ran = true
	for k in ([]string{"s1", "s2", "s3"}) do append(&scan.earlier.order, strings.clone(k)) // d1_earlier_read
	_ = apply_diri1_migration_scan(app, &scan)
	diri1_scan_destroy(&scan)
	testing.expect_value(t, app.ui_view.imported_n, len(app.ui_view.imported) > 0 ? 3 : 0)
	ui_imported_clear(app)
	return app
}

@(private = "file")
old_ids_free :: proc(app: ^App_State) {
	for &x in app.terms do if x != nil { // the restored split showed it
		term_session_destroy(x)
		x = nil
	}
	fam_app_free(app)
}

@(private = "file")
old_ids_check :: proc(t: ^testing.T, app: ^App_State, what: string) {
	testing.expect_value(t, app.agent_count, 8)
	testing.expect_value(t, len(app.ui_view.entries), 4)
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		title := string(a.title_buf[:a.title_len])
		testing.expectf(t, term_row_is_dterm_id(agent_id(a)), "%s: %s has id %s", what, title, agent_id(a))
		v, has := ui_view_get(&app.ui_view, agent_id(a))
		switch title {
		case "row a", "row b", "s2": testing.expectf(t, has && v.settled_at > 0 && v.snoozed_until == 0, "%s: %s is settled", what, title)
		case "row e":                testing.expectf(t, has && v.settled_at == 0 && v.snoozed_until == 4000000000, "%s: %s is snoozed", what, title)
		case:                        testing.expectf(t, !has, "%s: %s has no state", what, title)
		}
	}
	for k in app.ui_view.entries do testing.expect(t, term_row_is_dterm_id(k), k)
}

@(test)
test_old_row_numbers_move_to_the_new_ids :: proc(t: ^testing.T) {
	// Restoring a split starts its terminals: not in another test's daemon.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	for layout_first in ([2]bool{false, true}) {
		dir := store_test_dir("old-ids", {{"layout.json", OLD_LAYOUT}, {"ui-state.json", OLD_UI}, {"terms/index.json", OLD_TERMS}})
		defer os.remove_all(dir)
		app := old_ids_launch(t, dir, layout_first)
		defer old_ids_free(app)
		old_ids_check(t, app, "first launch")
		testing.expect(t, app.splits[0].active && app.splits[0].pane_count == 2)

		// The next launch reads what this one wrote. The split is gone, so rows come up in another order.
		ui := strings.builder_make(context.temp_allocator)
		ui_view_serialize(app, &ui)
		testing.expect(t, store_save(fmt.tprintf("%s/ui-state.json", dir), strings.to_string(ui)))
		testing.expect(t, store_save(fmt.tprintf("%s/layout.json", dir), `{"version":2,"splits":[],"active":{}}`))
		again := old_ids_launch(t, dir, layout_first)
		defer old_ids_free(again)
		old_ids_check(t, again, "second launch")
	}
}

// Fewer rows than numbers: what is left is dropped, never given to a later row.
@(test)
test_old_row_numbers_left_over_are_dropped :: proc(t: ^testing.T) {
	dir := store_test_dir("old-ids-left", {
		{"layout.json", `{"version":1,"splits":[],"active":{"pane":{"k":"term","title":"one"}}}`}, // never started: no id in the file
		{"ui-state.json", `{"threads":{"term-1":{"settled_at":9},"term-2":{"settled_at":9},"hist-3":{"settled_at":9},"t-1":{"settled_at":9}}}`},
	})
	defer os.remove_all(dir)
	app := fam_app_make()
	defer fam_app_free(app)
	ui, _ := store_open(.Ui_State, fmt.tprintf("%s/ui-state.json", dir))
	ui_view_from_json(&app.ui_view, ui)
	layout, _ := store_open(.Layout, fmt.tprintf("%s/layout.json", dir))
	one := layout_make_terminal(app, layout["active"].(json.Object)["pane"].(json.Object))
	o := make(json.Object, allocator = context.temp_allocator)
	o["title"] = json.String("one")
	two := layout_make_terminal(app, o)
	_, has1 := ui_view_get(&app.ui_view, one)
	_, has2 := ui_view_get(&app.ui_view, two)
	_, chat := ui_view_get(&app.ui_view, "t-1")
	testing.expect(t, has1 && !has2 && chat)
	testing.expect_value(t, len(app.ui_view.entries), 2)

	// A terminal in a split that was never started keeps its id across launches.
	sb := strings.builder_make(context.temp_allocator)
	layout_write_agent(app, &sb, find_agent_idx_by_id(app, one))
	v, _ := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	next := fam_app_make()
	defer fam_app_free(next)
	testing.expect_value(t, layout_make_terminal(next, v.(json.Object)), one)
	testing.expect_value(t, row_terminal(&next.agents[0]).dterm_id_len, 0)
}

@(test)
test_d1_row_closed_by_an_agent_stays_closed :: proc(t: ^testing.T) {
	app := fam_app_make()
	defer fam_app_free(app)
	scan := Diri1_Migration_Scan{found_diri1_dir = true}
	defer diri1_scan_destroy(&scan)
	append(&scan.sessions, Diri1_Migrated_Session{source_id = strings.clone("src-1"), title = strings.clone("Imported"), agent = .Claude, updated_unix = 5})
	_ = apply_diri1_migration_scan(app, &scan)
	id := strings.clone(d1_row_id(d1_sid_hash("src-1")), context.temp_allocator)
	testing.expect(t, term_row_is_dterm_id(id), id)
	testing.expect(t, find_agent_idx_by_id(app, id) >= 0, "a row, not opened since launch")
	fam_app_apply(app, fmt.tprintf(`{{"ev":"terms","terms":[],"closed":["%s"]}}`, id))
	testing.expect_value(t, app.agent_count, 0)
	d1_rows_sync(app)
	_ = apply_diri1_migration_scan(app, &scan)
	testing.expect_value(t, app.agent_count, 0) // a later scan leaves it out
}

// ── Who started a turn ───────────────────────────────────────────────────────

@(test)
test_fam_turn_origin_saved_and_queued :: proc(t: ^testing.T) {
	d: Daemon
	store_state_init(&d.state)
	defer {
		for &j in d.jobs do daemon_job_destroy(&j)
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
	}
	append(&d.state.threads, Store_Thread{id = strings.clone("t-kid"), parent_id = strings.clone(P1), title = strings.clone("Kid"), model_id = strings.clone("claude-haiku-4-5"), running = true})
	th := &d.state.threads[0]
	fam_turn_started(th, P1)
	append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-kid"), msg_idx = -1, stdout_fd = -1, stderr_fd = -1})
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-kid","prompt":"mine","mode":"queue"}`)
	daemon_handle_client_line(&d, -1, `{"op":"send","thread_id":"t-kid","prompt":"theirs","mode":"queue","sender_session_id":"` + P1 + `"}`)

	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state, true)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &st)) do return
	testing.expect_value(t, st.threads[0].turn_by, P1)
	testing.expect_value(t, len(st.threads[0].queued), 2)
	testing.expect_value(t, st.threads[0].queued[0].by, "")
	testing.expect_value(t, st.threads[0].queued[1].by, P1)

	// A steer goes on with the parent's turn; the next turn is whoever sent it.
	testing.expect_value(t, fam_turn_by(&d, th, "", true), P1)
	testing.expect_value(t, fam_turn_by(&d, th, "", false), "")
	fam_turn_started(th, "")
	testing.expect_value(t, fam_turn_by(&d, th, "", true), "")
	testing.expect_value(t, fam_turn_by(&d, th, P1, true), P1)
	fam_turn_started(th, P1)
	daemon_job_destroy(&d.jobs[0])
	clear(&d.jobs)
	th.running = false
	testing.expect_value(t, fam_turn_by(&d, th, "", true), "")
}

// PNGs (synthetic rows): odin test ... -define:FAM_PNG_OUT=<dir>
FAM_PNG_OUT :: #config(FAM_PNG_OUT, "")

@(test)
test_fam_sidebar_png :: proc(t: ^testing.T) {
	when FAM_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	W, H :: f32(640), f32(560)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(FAM_PNG_OUT)
	for shot in ([]string{"nested", "collapsed", "parent-settled"}) {
		for dark in ([2]bool{true, false}) {
			app := fam_app_make()
			defer fam_app_free(app)
			now := diri_now_unix()
			p := row(app, P1, "", "Port the parser", .Terminal, now - 120)
			c := row(app, C1, P1, "Write the parser tests", .Terminal, now - 300)
			row(app, "t-1", P1, "Review the grammar", .Chat, now - 900)
			row(app, "dt00000000000000c1", "", "Profile cold start", .Terminal, now - 7200)
			row(app, "t-3", "", "Release notes", .Chat, now - 3600, 1)
			app.agents[p].turn = shot != "parent-settled" ? .Working : .Idle
			app.agents[c].turn = .Working
			app.active_agent = p
			if shot == "collapsed" do sbg_tree_toggle(app, p)
			if shot == "parent-settled" {
				app.active_agent = 3
				sbg_settle(app, p)
				app.sbg.closed_open = true
			}
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			sm := size_metrics(app.size_tier)
			lay := compute_shell_layout(W, H, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
			sg := compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, H, lay.sidebar_clip_r)
			app.sidebar_scroll.content_h = sg.content_h
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, sm, -1, -1, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/sidebar-%s-%s.png", FAM_PNG_OUT, shot, dark ? "dark" : "light")
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
		}
	}
}

// A message is typed in, then gets its Return a moment later. The agent can quit in between: the
// Return must not run in the shell, and the message must still be there for the next agent.
@(test)
test_fam_message_outlives_the_agent_it_was_typed_into :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.heap_allocator()
	c: Daemon_Client
	peer := ac_connect(&c) // stands in for the PTY
	defer ac_disconnect(&c, peer)
	d := Dterm{id = P1, agent = .Shell, running = true, conn = -1, ts = term_session_create(80, 24)}
	defer term_session_destroy(d.ts)
	defer delete(d.tin)
	defer d.ts.master_fd = -1
	defer fam_destroy(&d)
	d.ts.master_fd, d.ts.pid = c.fd.?, -1
	now := dterm_now_ms()
	append(&d.fam.inbox, Dterm_Msg{text = strings.clone("Tests are green, please merge"), pasted = true})
	d.fam.step_ms = now

	d.ts.tn.valid = true // `claude` was run by hand here; the shell's prompt is back
	d.ts.tn.prog.agent = .Shell
	fam_tick(&d, now)
	testing.expect_value(t, ac_drain(peer), "")
	if testing.expect_value(t, len(d.fam.inbox), 1) do testing.expect(t, !d.fam.inbox[0].pasted, "typed again for the next agent")
}

@(private = "file")
Fam_Post_Capture :: struct {
	to:     string,
	from:   string,
	text:   string,
	kind:   Fam_Message_Kind,
	status: string,
}

@(private = "file", thread_local)
g_test_fam_posts: [dynamic]Fam_Post_Capture

@(private = "file")
test_fam_post_capture_hook :: proc(d: ^Daemon, to, from, text: string, kind: Fam_Message_Kind, status: string) -> bool {
	if !term_row_is_dterm_id(to) do return false
	append(&g_test_fam_posts, Fam_Post_Capture{
		to     = strings.clone(to),
		from   = strings.clone(from),
		text   = strings.clone(text),
		kind   = kind,
		status = strings.clone(status),
	})
	return true
}

@(private = "file")
test_fam_posts_clear :: proc() {
	for p in g_test_fam_posts {
		delete(p.to)
		delete(p.from)
		delete(p.text)
		delete(p.status)
	}
	clear(&g_test_fam_posts)
}

// Calling diri_report_to_parent with a terminal status ("done", "blocked", "failed") must not
// wake the parent a second time when the child chat turn ends.
@(test)
test_report_to_parent_deduplicates_turn_end_relay :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	g_fam_post_test_hook = test_fam_post_capture_hook
	defer {
		g_fam_post_test_hook = nil
		test_fam_posts_clear()
		delete(g_test_fam_posts)
		g_test_fam_posts = {}
	}

	make_child_turn :: proc(d: ^Daemon, id, parent_id, reply_text: string) -> Daemon_Job {
		append(&d.state.threads, Store_Thread{
			id        = strings.clone(id),
			parent_id = strings.clone(parent_id),
			title     = strings.clone("Worker"),
			model_id  = strings.clone("claude-haiku-4-5"),
			group_idx = -1,
			running   = true,
		})
		th := &d.state.threads[len(d.state.threads) - 1]
		fam_turn_started(th, parent_id)
		append(&th.messages, Store_Message{from_user = true, text = strings.clone("do work")})
		append(&th.messages, Store_Message{text = strings.clone(reply_text), model_id = strings.clone("claude-haiku-4-5")})
		return Daemon_Job{thread_id = strings.clone(id), msg_idx = 1, stdout_fd = -1, stderr_fd = -1}
	}

	// 1. Terminal parent + chat child: report_to_parent(done) suppresses fam_turn_finished (.Finished).
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		test_fam_posts_clear()

		job := make_child_turn(&d, "t-kid-term", P1, "All done, reported back.")
		defer daemon_job_destroy(&job)
		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"` + P1 + `","child_session_id":"t-kid-term","status":"done","summary":"PR #60 merged."}`)
		testing.expect_value(t, len(g_test_fam_posts), 1)
		if len(g_test_fam_posts) == 1 {
			testing.expect_value(t, g_test_fam_posts[0].kind, Fam_Message_Kind.Report)
			testing.expect_value(t, g_test_fam_posts[0].status, "done")
		}
		_ = daemon_finish_job(&d, &job)
		testing.expect_value(t, len(g_test_fam_posts), 1)
		// Report flag is cleared after the turn finishes so a future turn relays normally.
		testing.expect(t, !fam_turn_reported(&d.state.threads[0], P1), "cleared on finish")
	}

	// 2. Chat parent + chat child: report_to_parent(done) suppresses daemon_deliver_to_parent.
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-par"), title = strings.clone("Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		job := make_child_turn(&d, "t-kid-chat", "t-par", "I reported this back to the orchestrator.")
		defer daemon_job_destroy(&job)

		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-par","child_session_id":"t-kid-chat","status":"done","summary":"Fixed the bug."}`)
		pi := store_find_thread(&d.state, "t-par")
		testing.expect_value(t, len(d.state.threads[pi].messages), 1)
		testing.expect(t, d.state.threads[pi].messages[0].mention.relay, "report is queued for relay")

		_ = daemon_finish_job(&d, &job)
		pi = store_find_thread(&d.state, "t-par")
		testing.expect_value(t, len(d.state.threads[pi].messages), 1)
	}

	// 3. Mid-turn status="update" must NOT suppress turn-end auto-relay (terminal and chat parents).
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		test_fam_posts_clear()

		// Terminal parent
		job_t := make_child_turn(&d, "t-kid-upd-t", P1, "Final answer after update.")
		defer daemon_job_destroy(&job_t)
		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"` + P1 + `","child_session_id":"t-kid-upd-t","status":"update","summary":"Halfway through."}`)
		_ = daemon_finish_job(&d, &job_t)
		testing.expect_value(t, len(g_test_fam_posts), 2)
		if len(g_test_fam_posts) == 2 {
			testing.expect_value(t, g_test_fam_posts[0].kind, Fam_Message_Kind.Report)
			testing.expect_value(t, g_test_fam_posts[1].kind, Fam_Message_Kind.Finished)
		}

		// Chat parent
		append(&d.state.threads, Store_Thread{id = strings.clone("t-par-upd"), title = strings.clone("Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		job_c := make_child_turn(&d, "t-kid-upd-c", "t-par-upd", "Final answer after update.")
		defer daemon_job_destroy(&job_c)
		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-par-upd","child_session_id":"t-kid-upd-c","status":"update","summary":"Still running tests."}`)
		_ = daemon_finish_job(&d, &job_c)
		pi := store_find_thread(&d.state, "t-par-upd")
		testing.expect_value(t, len(d.state.threads[pi].messages), 2)
		if len(d.state.threads[pi].messages) == 2 {
			testing.expect(t, d.state.threads[pi].messages[1].mention.relay, "final reply relays after update")
			testing.expect_value(t, d.state.threads[pi].messages[1].text, "Final answer after update.")
		}
	}

	// 5. Tagged group-chat block: settles the pending UI block with final text, but leaves relay=false.
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-par-tag"), title = strings.clone("Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		job := make_child_turn(&d, "t-kid-tag", "t-par-tag", "Closing reply.")
		defer daemon_job_destroy(&job)
		group_post_block(&d.state.threads[0], "t-kid-tag", "claude-haiku-4-5", "@Opus", "check this", 100)

		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-par-tag","child_session_id":"t-kid-tag","status":"done","summary":"Checked and fixed."}`)
		_ = daemon_finish_job(&d, &job)
		pi := store_find_thread(&d.state, "t-par-tag")
		// Message 0 = tagged UI block (settled, relay=false); Message 1 = report_to_parent (agent_only, relay=true).
		testing.expect_value(t, len(d.state.threads[pi].messages), 2)
		if len(d.state.threads[pi].messages) == 2 {
			blk := &d.state.threads[pi].messages[0]
			testing.expect(t, !blk.mention.pending, "pending block settled so UI does not stay stuck")
			testing.expect_value(t, blk.text, "Closing reply.")
			testing.expect(t, !blk.mention.relay, "settled block does not relay a second time")
			rep := &d.state.threads[pi].messages[1]
			testing.expect(t, rep.mention.relay && rep.mention.reply_to_sender == GROUP_FROM_REPORT, "only the report relays")
		}
	}

	// 6. Non-parent target: reporting to a different session must NOT suppress auto-relay to th.parent_id.
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-par-real"), title = strings.clone("Real parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		append(&d.state.threads, Store_Thread{id = strings.clone("t-other"), title = strings.clone("Other"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		job := make_child_turn(&d, "t-kid-other", "t-par-real", "Done for real parent.")
		defer daemon_job_destroy(&job)

		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-other","child_session_id":"t-kid-other","status":"done","summary":"FYI other."}`)
		_ = daemon_finish_job(&d, &job)
		pi := store_find_thread(&d.state, "t-par-real")
		oi := store_find_thread(&d.state, "t-other")
		testing.expect_value(t, len(d.state.threads[oi].messages), 1)
		testing.expect_value(t, len(d.state.threads[pi].messages), 1)
		if len(d.state.threads[pi].messages) == 1 {
			testing.expect_value(t, d.state.threads[pi].messages[0].text, "Done for real parent.")
			testing.expect(t, d.state.threads[pi].messages[0].mention.relay, "real parent still receives auto-relay")
		}
	}

	// 7. notify_on_completion: terminal report_to_parent to notify_caller_id suppresses duplicate completion notice.
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-caller"), title = strings.clone("Caller"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})
		job := make_child_turn(&d, "t-kid-notify", "t-caller", "Finished task.")
		defer daemon_job_destroy(&job)
		ci := store_find_thread(&d.state, "t-kid-notify")
		d.state.threads[ci].notify_on_completion = true
		d.state.threads[ci].notify_caller_id = strings.clone("t-caller")

		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-caller","child_session_id":"t-kid-notify","status":"done","summary":"Task done."}`)
		_ = daemon_finish_job(&d, &job)
		ci = store_find_thread(&d.state, "t-kid-notify")
		pi := store_find_thread(&d.state, "t-caller")
		testing.expect(t, d.state.threads[ci].notify_completion_sent, "marked sent so no second completion notice fires")
		testing.expect_value(t, len(d.state.threads[pi].messages), 1)
	}

	// 8. result_schema: typed result submitted before report is included and deduplicated;
	//    missing result before report still delivers at turn end once submitted.
	{
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-par-res"), title = strings.clone("Parent"), model_id = strings.clone("claude-opus-5-5"), group_idx = -1})

		// 8a: submit_result then report_to_parent(done) -> report carries Result JSON, turn end suppressed.
		job1 := make_child_turn(&d, "t-kid-res1", "t-par-res", "All done.")
		defer daemon_job_destroy(&job1)
		ci1 := store_find_thread(&d.state, "t-kid-res1")
		d.state.threads[ci1].result_schema = strings.clone(`{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}`)
		v1, _ := json.parse_string(`{"ok":true}`, allocator = context.temp_allocator)
		testing.expect_value(t, daemon_submit_result(&d, "t-kid-res1", v1), "")
		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-par-res","child_session_id":"t-kid-res1","status":"done","summary":"Verified."}`)
		_ = daemon_finish_job(&d, &job1)
		pi := store_find_thread(&d.state, "t-par-res")
		testing.expect_value(t, len(d.state.threads[pi].messages), 1)
		if len(d.state.threads[pi].messages) == 1 {
			testing.expect(t, strings.contains(d.state.threads[pi].messages[0].text, `{"ok":true}`), d.state.threads[pi].messages[0].text)
		}

		// 8b: report_to_parent(done) before submit_result -> NOT suppressed, turn end delivers submitted result.
		job2 := make_child_turn(&d, "t-kid-res2", "t-par-res", "Submitted result.")
		defer daemon_job_destroy(&job2)
		ci2 := store_find_thread(&d.state, "t-kid-res2")
		d.state.threads[ci2].result_schema = strings.clone(`{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}`)
		daemon_handle_client_line(&d, -1, `{"op":"report_to_parent","parent_session_id":"t-par-res","child_session_id":"t-kid-res2","status":"done","summary":"Reporting early."}`)
		v2, _ := json.parse_string(`{"ok":false}`, allocator = context.temp_allocator)
		testing.expect_value(t, daemon_submit_result(&d, "t-kid-res2", v2), "")
		_ = daemon_finish_job(&d, &job2)
		pi = store_find_thread(&d.state, "t-par-res")
		testing.expect_value(t, len(d.state.threads[pi].messages), 3)
		if len(d.state.threads[pi].messages) == 3 {
			testing.expect(t, strings.contains(d.state.threads[pi].messages[2].text, `{"ok":false}`), d.state.threads[pi].messages[2].text)
		}
	}
}
