package diri

// The app's side of terminals as sessions: the daemon's "terms" list applied to the sidebar rows
// (parent, age, status of tabs not opened since launch), rows for terminals opened by an agent, and
// rows removed when an agent closes a terminal. Runs only when the daemon sent a new list.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

Fam_App :: struct {
	applied: u32,
	known:   [dynamic]string, // terminals that had a row in this run: a closed one never comes back from a late list
}

g_fam_app: Fam_App

// A new terminal row's id. The daemon's terminal takes the same one when it starts, so the row, the
// agent inside it and the daemon all mean the same session, across relaunches.
term_row_new_id :: proc(a: ^Agent_Thread) -> string {
	id := dterm_new_id(a.id_buf[:])
	a.id_len = len(id)
	return id
}

term_row_is_dterm_id :: proc(id: string) -> bool {
	if len(id) != 18 || !(strings.has_prefix(id, "dt") || strings.has_prefix(id, "d1")) do return false // d1: from Diri 1.0 (diri1_rows.odin)
	for c in transmute([]u8)id[2:] do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// ── Ids before terminals had their own ───────────────────────────────────────
//
// Rows used to be numbered as they came up (term-3, d1-7) by app.next_term_seq, and the sidebar
// state in ui-state.json (settled, snoozed, visits) is filed under those. The counter still runs the
// same way, so at the first launch with the new ids each restored row's number is known: what was
// filed under it moves to the row, and the numbers are dropped. Nothing writes them any more.

term_old_id_moved :: proc(app: ^App_State, prefix, id: string) {
	old := fmt.tprintf("%s%d", prefix, app.next_term_seq)
	v, ok := ui_view_get(&app.ui_view, old)
	if !ok do return
	if _, has := ui_view_get(&app.ui_view, id); !has do ui_view_put(&app.ui_view, id, v)
	k, _ := delete_key(&app.ui_view.entries, old)
	delete(k, runtime.heap_allocator())
	app.ui_view.moved = true
	sbg_mark_dirty(app, false)
}

// The rows that could claim a number have done so.
term_old_ids_done :: proc(app: ^App_State, prefixes: ..string) {
	gone := make([dynamic]string, 0, 8, context.temp_allocator)
	for k in app.ui_view.entries do for p in prefixes do if strings.has_prefix(k, p) {
		append(&gone, k)
		break
	}
	for k in gone {
		_, _ = delete_key(&app.ui_view.entries, k)
		delete(k, runtime.heap_allocator())
	}
	if app.ui_view.moved || len(gone) > 0 do ui_view_save(app)
	app.ui_view.moved = false
}

// Both launch imports (1.0, herdr) number their rows d1-N.
term_old_d1_done :: proc(app: ^App_State) {
	if !g_bg_diri1_in_flight && !g_wl_herdr_in_flight && !app.d1_rows.has_scan do term_old_ids_done(app, "d1-")
}

// Terminals are "dt…" (dterm_new_id) or, brought over from Diri 1.0, "d1<hash>"; chats are neither.
term_id_is_terminal :: proc(id: string) -> bool {
	_, d1 := d1_hash_of_term(id)
	return d1 || strings.has_prefix(id, "dt")
}

fam_app_know :: proc(id: string) {
	for k in g_fam_app.known do if k == id do return
	context.allocator = runtime.heap_allocator()
	append(&g_fam_app.known, strings.clone(id))
}

fam_client_take :: proc(c: ^Daemon_Client, line: string) {
	delete(c.terms_line)
	c.terms_line = strings.clone(line)
	c.terms_version += 1
}

// The rows of the daemon's terminals are here.
fam_app_heard :: proc(app: ^App_State) -> bool {
	return app.client.terms_version > 0 && app.client.terms_version == g_fam_app.applied
}

fam_app_tick :: proc(app: ^App_State) {
	if app.client.terms_version == g_fam_app.applied || !app.layout_store.restored || sb_drag_active(&app.sb_drag) do return
	g_fam_app.applied = app.client.terms_version
	fam_app_apply(app, app.client.terms_line)
}

fam_app_apply :: proc(app: ^App_State, line: string) {
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return
	root, _ := v.(json.Object)
	closed, _ := root["closed"].(json.Array)
	for e in closed {
		id, _ := e.(json.String)
		if i := dterm_agent_index(app, id); i >= 0 do fam_app_remove(app, i)
		// An imported row not opened since launch, whose terminal was closed earlier.
		if i := find_agent_idx_by_id(app, id); i >= 0 && app.agents[i].kind == .Terminal do fam_app_remove(app, i)
	}
	terms, _ := root["terms"].(json.Array)
	for e in terms {
		o := e.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		i := dterm_agent_index(app, id)
		if i < 0 {
			if fam_app_is_known(id) do continue
			i = fam_app_add(app, id, o)
			if i < 0 do continue
		}
		fam_app_know(id)
		fam_app_row(app, i, o)
	}
	if app.agent_count > 0 do app.active_agent = min(app.active_agent, app.agent_count - 1)
}

@(private = "file")
fam_app_is_known :: proc(id: string) -> bool {
	for k in g_fam_app.known do if k == id do return true
	return false
}

@(private = "file")
fam_app_add :: proc(app: ^App_State, id: string, o: json.Object) -> int {
	row := make(json.Object, allocator = context.temp_allocator)
	for k in ([]string{"agent", "cwd", "resume", "project", "title"}) do row[k] = json.String(json_obj_str(o, k, ""))
	row["named"] = json.Boolean(json_obj_bool(o, "named", false))
	row["ts"] = json.Integer(json_obj_i64(o, "active_at", 0))
	row["dt"] = json.String(id)
	_ = layout_make_terminal(app, row)
	i := dterm_agent_index(app, id)
	if i >= 0 do expand_project_if_valid(app, app.agents[i].group)
	return i
}

@(private = "file")
fam_app_remove :: proc(app: ^App_State, i: int) {
	a := &app.agents[i]
	if a.term_slot >= 0 && a.term_slot < MAX_TERM_SESSIONS && app.terms[a.term_slot] != nil {
		term_session_destroy(app.terms[a.term_slot])
		app.terms[a.term_slot] = nil
		a.term_slot = -1
	}
	close_session_at(app, i, false)
}

@(private = "file")
fam_app_row :: proc(app: ^App_State, i: int, o: json.Object) {
	a := &app.agents[i]
	a.parent_id_len = copy(a.parent_id_buf[:], json_obj_str(o, "parent", ""))
	if r := json_obj_str(o, "resume", ""); len(r) > 0 && len(r) <= len(a.term_resume_buf) do a.term_resume_len = copy(a.term_resume_buf[:], r) // the conversation it is at now
	if at := json_obj_i64(o, "active_at", 0); at > 0 do a.sort_ts = at
	if app_term_for_agent(app, i) != nil do return // its own copy of the screen says the rest (poll_all_terminals)
	if _, says := o["named"]; says do a.named = json_obj_bool(o, "named", false) // session_rename.odin
	if t := json_obj_str(o, "title", ""); len(t) > 0 && !diri1_title_hold(a) {
		a.title_len = set_buf(a.title_buf[:], t)
		a.has_key = false
	}
	if p := dterm_agent_from_name(json_obj_str(o, "program", "")); p != .Shell do a.term_agent = p
	was := a.is_thinking || a.needs_attention
	st := json_obj_str(o, "status", "")
	a.is_thinking = st == "working"
	a.needs_attention = st == "needs_input"
	if a.is_thinking || a.needs_attention {
		a.seen_term_done = false
		a.status_forced_unread = false
		a.has_reply = false
	} else if was && st == "done" {
		a.has_reply = !is_agent_visible(app, i)
		a.seen_term_done = !a.has_reply
	}
}

// Terminals without a daemon copy (on a host, or run by the app): a turn starting or ending is
// activity. True when the row's time changed.
fam_app_note_turn :: proc(a: ^Agent_Thread, ts: ^Term_Session) -> bool {
	if ts.dterm do return false
	working := ts.status == .Working
	if working == ts.row_working do return false
	ts.row_working = working
	now := diri_now_unix()
	if a.sort_ts >= now do return false
	a.sort_ts = now
	return true
}

// The row a child nests under when its parent is a hidden copy of the same conversation.
fam_app_shown_parent :: proc(app: ^App_State, j: int) -> int {
	if !app.agents[j].dup_hidden do return j
	id := dup_row_resume(&app.agents[j])
	if len(id) == 0 do return j
	for k in 0 ..< app.agent_count do if k != j && !app.agents[k].dup_hidden && dup_row_resume(&app.agents[k]) == id do return k
	return j
}

remote_row_touched :: proc(app: ^App_State, a: ^Agent_Thread) {
	id := agent_id(a)
	if !strings.has_prefix(id, REMOTE_ID_PREFIX) do return
	if k := remote_record_index(id[len(REMOTE_ID_PREFIX):]); k >= 0 {
		g_remote.records[k].ts = a.sort_ts
		remote_save_sessions()
	}
}
