package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// The first launch after an update from an Odin that already imported from Diri 1.0.
//
// That Odin kept no list of the sessions it imported. At every launch it made all of them again, as
// rows "d1-1", "d1-2", … newest first, and wrote nothing down when one was closed. diri1_rows.json
// starts here, so this works out what became of each session from the files it did leave:
//
//   still open    a terminal or chat has the conversation: that row stays the only one
//   closed        its terminal or chat is marked closed, and nothing else shows it
//   settled       ui-state.json had "d1-<n>": the n-th session of that launch. Reading the file makes
//                 it "imported", by place in that list (store_migrate.odin)
//   anything else has a row: the old build showed it at every launch, closed before or not, and
//                 left no trace of which. Closed in this build, it stays closed.
//
// Runs once: with diri1_rows.json there, none of this is looked at.

D1_Earlier :: struct {
	ran:   bool,
	at:    i64,             // when the earlier Odin last wrote its import marker
	order: [dynamic]string, // 1.0 ids in the order the old build numbered them
}

// Which sessions the scan leaves out but the old build listed.
D1_Stale :: struct {
	sid:     string,
	resume:  string,
	updated: i64,
}

D1_OLD_ROWS :: 160 // the old build's limit

// What an earlier Odin left, seen before this one writes anything (main, diri1_rest_seed_window).
Diri1_Earlier_Found :: struct {
	ran:        bool,
	at:         i64,
	open, shut: [dynamic]string, // conversations of the terminals in terms/index.json
}
g_d1_earlier: Diri1_Earlier_Found

d1_earlier_find :: proc(data_dir: string) -> (f: Diri1_Earlier_Found) {
	if os.exists(fmt.tprintf("%s/diri1_rows.json", data_dir)) do return
	mp := fmt.tprintf("%s/diri1_import.json", data_dir)
	if fi, err := os.stat(mp, context.temp_allocator); err == nil {
		m := diri1_marker_load(mp)
		defer diri1_marker_destroy(&m)
		// "seen" is this build's own: a launch of it that ended before the list was written.
		if !m.has_seen && (m.layout || len(m.applied) > 0) do f.ran, f.at = true, time.to_unix_seconds(fi.modification_time)
	}
	if os.exists(fmt.tprintf("%s/migrated_diri1.ids", data_dir)) do f.ran = true
	if !f.ran {
		ui, _ := store_read(.Ui_State, fmt.tprintf("%s/ui-state.json", data_dir))
		if imported, _ := ui["imported"].(json.Object); len(imported) > 0 do f.ran, f.at = true, json_obj_i64(ui, "imported_at")
	}
	// Now, because the daemon drops its closed terminals when it starts.
	if f.ran do d1_earlier_terms(fmt.tprintf("%s/terms/index.json", data_dir), &f.open, &f.shut)
	return
}

d1_earlier_destroy :: proc(scan: ^Diri1_Migration_Scan) {
	for s in scan.earlier.order do delete(s)
	delete(scan.earlier.order)
	for s in scan.stale {
		delete(s.sid)
		delete(s.resume)
	}
	delete(scan.stale)
}

// Background, after the scan: marks the sessions that were closed and notes the old numbering.
d1_earlier_read :: proc(scan: ^Diri1_Migration_Scan, found: Diri1_Earlier_Found, data_dir: string) {
	if !found.ran || !scan.found_diri1_dir do return
	scan.earlier.ran = true
	scan.earlier.at = found.at

	// The old build's list: no archived or remote ones, and also what 1.0 had already closed.
	Old :: struct {
		sid, resume: string,
		updated: i64,
	}
	olds := make([dynamic]Old, 0, len(scan.sessions) + len(scan.stale), context.temp_allocator)
	moved := false
	for &s in scan.sessions {
		if s.archived || len(s.host) > 0 || len(s.launch.bad_host) > 0 do continue
		if found.at > 0 && s.created_unix > found.at do continue
		if found.at > 0 && s.updated_unix > found.at do moved = true
		append(&olds, Old{s.source_id, s.resume_id, s.updated_unix})
	}
	for s in scan.stale do append(&olds, Old{s.sid, s.resume, s.updated})
	slice.sort_by(olds[:], proc(a, b: Old) -> bool {return a.updated != b.updated ? a.updated > b.updated : a.sid < b.sid})
	if !moved { // used in 1.0 since: the numbers can't be told any more
		had := make(map[string]bool, len(olds), context.temp_allocator)
		for o in olds {
			if len(scan.earlier.order) >= D1_OLD_ROWS do break
			if len(o.resume) > 0 && o.resume in had do continue // one row per conversation
			if len(o.resume) > 0 do had[o.resume] = true
			append(&scan.earlier.order, strings.clone(o.sid))
		}
	}

	ids := make(map[string]bool, 64, context.temp_allocator)
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/migrated_diri1.ids", data_dir), context.temp_allocator); err == nil {
		rest := string(data)
		for line in strings.split_lines_iterator(&rest) do if l := strings.trim_space(line); len(l) > 0 do ids[l] = true
	}
	open := make(map[string]bool, 64, context.temp_allocator) // conversations and, for shells, title + folder
	shut := make(map[string]bool, 64, context.temp_allocator)
	for k in found.open do open[k] = true
	for k in found.shut do shut[k] = true
	chats := make(map[string]i64, 64, context.temp_allocator)
	d1_earlier_chats(fmt.tprintf("%s/journal/%s", data_dir, JOURNAL_CLOSED_FILE), &chats)
	alike := make(map[string]int, 64, context.temp_allocator)
	for &s in scan.sessions do if len(s.resume_id) == 0 do alike[d1_earlier_plain_key(s.agent, s.cwd, s.title)] += 1
	for &s in scan.sessions {
		key := len(s.resume_id) > 0 ? s.resume_id : d1_earlier_plain_key(s.agent, s.cwd, s.title)
		if open[key] do continue
		if alike[key] > 1 do key = "" // which of them it was isn't known
		if s.source_id in ids || len(key) > 0 && shut[key] do s.was_closed = true
		if ts, ok := chats[s.resume_id]; ok && len(s.resume_id) > 0 && ts >= s.updated_unix do s.was_closed = true
	}
}

@(private = "file")
d1_earlier_plain_key :: proc(agent: Tui_Agent_Kind, cwd, title: string) -> string {
	return fmt.tprintf("%v\n%s\n%s", agent, cwd, title)
}

@(private = "file")
d1_earlier_terms :: proc(path: string, open, shut: ^[dynamic]string) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return
	root, _ := v.(json.Object)
	arr, _ := root["terms"].(json.Array)
	for e in arr {
		o := e.(json.Object) or_continue
		key := json_obj_str(o, "resume", "")
		if len(key) == 0 {
			title := ""
			if mv, merr := json.parse(transmute([]u8)json_obj_str(o, "meta", ""), allocator = context.temp_allocator); merr == .None {
				mo, _ := mv.(json.Object)
				title = json_obj_str(mo, "title", "")
			}
			key = d1_earlier_plain_key(dterm_agent_from_name(json_obj_str(o, "agent", "Shell")), json_obj_str(o, "launch_cwd", ""), title)
		}
		if json_obj_bool(o, "closed", false) do append(shut, strings.clone(key))
		else do append(open, strings.clone(key))
	}
}

// Conversations of closed chats, with when each was closed last. The file holds whole chats: one line
// at a time, and only the ids are kept.
@(private = "file")
d1_earlier_chats :: proc(path: string, out: ^map[string]i64) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return
	defer delete(data)
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, `{"r":"c"`) do continue
		v, jerr := json.parse(transmute([]u8)line)
		defer json.destroy_value(v)
		if jerr != .None do continue
		o := v.(json.Object) or_continue
		ts := json_obj_i64(o, "ts", 0)
		st := o["state"].(json.Object) or_continue
		threads := st["threads"].(json.Array) or_continue
		for t in threads {
			to := t.(json.Object) or_continue
			for k in ([4]string{"claude_sid", "codex_sid", "gemini_sid", "grok_sid"}) {
				if c := json_obj_str(to, k, ""); len(c) > 0 && ts > out[c] do out[strings.clone(c, context.temp_allocator)] = ts
			}
		}
	}
}

// Main thread, with the rows already made: what was settled or snoozed in the earlier build goes to
// the row of the session that had that place in its list. One a saved terminal showed had none.
// herdr's sessions are counted on from there, by their own scan.
d1_earlier_numbers :: proc(app: ^App_State, scan: ^Diri1_Migration_Scan) {
	give :: proc(app: ^App_State, sid: string) {
		r := d1_row_find(&app.d1_rows, d1_sid_hash(sid))
		if r != nil && r.taken do return
		app.ui_view.imported_n += 1
		v, has := app.ui_view.imported[app.ui_view.imported_n]
		if !has || r == nil || r.closed do return
		id := d1_row_id(r.h)
		if _, already := ui_view_get(&app.ui_view, id); !already do ui_view_put(&app.ui_view, id, v)
		sbg_mark_dirty(app, false)
	}
	if len(app.ui_view.imported) == 0 do return
	if scan.earlier.ran {
		for sid in scan.earlier.order do give(app, sid)
	} else {
		for &s in scan.sessions do if strings.has_prefix(s.source_id, "herdr:") do give(app, s.source_id)
	}
}

// Launch imports (1.0, herdr, Rex) are in: what they didn't ask for belongs to sessions that are gone.
ui_imported_done :: proc(app: ^App_State) {
	if g_bg_diri1_in_flight || g_wl_herdr_in_flight || g_wl_rex_in_flight || app.d1_rows.has_scan || app.ui_view.imported == nil do return
	ui_imported_clear(app)
	ui_view_save(app)
}

ui_imported_clear :: proc(app: ^App_State) {
	delete(app.ui_view.imported)
	app.ui_view.imported, app.ui_view.imported_at = nil, 0
}
