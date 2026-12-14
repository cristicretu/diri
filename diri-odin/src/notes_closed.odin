package diri

import "core:os"
import "core:slice"
import "core:strings"

// ── Closing notes ────────────────────────────────────────────────────────────
//
// A note's file is the note; its sidebar row is just an open view of it. Closing the row (✕, ⌘W,
// the context menu) adds the note's id to `<notes dir>/.closed`, so launch does not reopen it and
// layout.json panes that named it are dropped (layout restore only resolves sessions that exist).
// Closed notes stay on disk and in the ⌘P palette; opening one from there takes it off the list.
//
// An untitled note with no text is not kept, as in Apple Notes: closing or leaving it moves its
// file to `<notes dir>/.trash`, and launch does the same for any such note left from before.

Closed_Note :: struct {
	id:    string, // heap
	title: string, // heap
}

Notes_Closed :: struct {
	loaded: bool,
	dir:    string, // heap; "" = the default notes dir
	items:  [dynamic]Closed_Note,
}

when ODIN_TEST {
	@(thread_local)
	g_notes_closed: Notes_Closed // tests run side by side
} else {
	g_notes_closed: Notes_Closed
}

// Last active session id, to notice when the user leaves a note (heap-free, fixed buffer).
@(private = "file")
g_note_leave_id: [96]u8
@(private = "file")
g_note_leave_len: int

@(private = "file")
notes_closed_path :: proc(dir: string) -> string {
	return strings.concatenate({note_resolve_dir(dir), "/.closed"}, context.temp_allocator)
}

notes_closed_reset :: proc(nc: ^Notes_Closed) {
	for &c in nc.items {
		delete(c.id)
		delete(c.title)
	}
	delete(nc.items)
	delete(nc.dir)
	nc^ = {}
}

// Reads `.closed` (one id per line) once; titles are filled in by notes_closed_hydrate.
notes_closed_load :: proc(nc: ^Notes_Closed, dir := "") {
	if nc.loaded do return
	nc.loaded = true
	if len(nc.dir) == 0 && len(dir) > 0 do nc.dir = strings.clone(dir)
	data, err := os.read_entire_file_from_path(notes_closed_path(nc.dir), context.temp_allocator)
	if err != nil do return
	s := string(data)
	for line in strings.split_lines_iterator(&s) {
		id := strings.trim_space(line)
		if !note_is_safe_id(id) || notes_closed_index(nc, id) >= 0 do continue
		append(&nc.items, Closed_Note{id = strings.clone(id), title = strings.clone(NOTE_UNTITLED)})
	}
}

notes_closed_index :: proc(nc: ^Notes_Closed, id: string) -> int {
	for c, i in nc.items do if c.id == id do return i
	return -1
}

notes_closed_save :: proc(nc: ^Notes_Closed) {
	sb := strings.builder_make(context.temp_allocator)
	for c in nc.items {
		strings.write_string(&sb, c.id)
		strings.write_byte(&sb, '\n')
	}
	d := note_resolve_dir(nc.dir)
	note_ensure_dir(d)
	bytes := transmute([]u8)strings.to_string(sb)
	_ = diri_atomic_write_file(strings.clone_to_cstring(notes_closed_path(nc.dir), context.temp_allocator), raw_data(bytes), i32(len(bytes)))
}

notes_closed_add :: proc(nc: ^Notes_Closed, id, title: string, save := true) {
	notes_closed_load(nc)
	if !note_is_safe_id(id) do return
	t := note_title_is_default(title) ? NOTE_UNTITLED : title
	if i := notes_closed_index(nc, id); i >= 0 {
		delete(nc.items[i].title)
		nc.items[i].title = strings.clone(t)
		return
	}
	append(&nc.items, Closed_Note{id = strings.clone(id), title = strings.clone(t)})
	if save do notes_closed_save(nc)
}

// Ids added to the file itself, off the main thread (diri1_notes.odin). What is loaded hears of them
// from d1_notes_apply.
notes_closed_append_file :: proc(dir: string, ids: []string) {
	if len(ids) == 0 do return
	path := notes_closed_path(dir)
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, string(data))
	if len(data) > 0 && data[len(data) - 1] != '\n' do strings.write_byte(&sb, '\n')
	have := strings.split_lines(string(data), context.temp_allocator)
	for id in ids {
		if slice.contains(have, id) do continue
		strings.write_string(&sb, id)
		strings.write_byte(&sb, '\n')
	}
	note_ensure_dir(note_resolve_dir(dir))
	_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(sb.buf), i32(len(sb.buf)))
}

// Opened again (palette, agent, undo close): no longer closed.
notes_closed_forget :: proc(nc: ^Notes_Closed, id: string) {
	notes_closed_load(nc)
	i := notes_closed_index(nc, id)
	if i < 0 do return
	delete(nc.items[i].id)
	delete(nc.items[i].title)
	ordered_remove(&nc.items, i)
	notes_closed_save(nc)
}

note_doc_is_blank :: proc(doc: ^Note_Doc) -> bool {
	if !note_title_is_default(doc.title) do return false
	for &b in doc.blocks {
		if len(strings.trim_space(b.text)) > 0 || len(strings.trim_space(b.detail)) > 0 do return false
		if b.kind == .Divider || b.kind == .Table do return false
	}
	return true
}

// Moves a note's file into `<dir>/.trash` (kept, not deleted).
note_move_to_trash :: proc(id: string, dir := "") -> bool {
	src, ok := note_file_path(id, dir, context.temp_allocator)
	if !ok do return false
	tdir := strings.concatenate({note_resolve_dir(dir), "/.trash"}, context.temp_allocator)
	note_ensure_dir(tdir)
	dst := strings.concatenate({tdir, "/", id, ".json"}, context.temp_allocator)
	return os.rename(src, dst) == nil
}

// Launch: trash blank untitled notes; returns whether `s` should get a sidebar row.
notes_hydrate_keep :: proc(nc: ^Notes_Closed, s: Note_Summary, dir := "") -> bool {
	notes_closed_load(nc, dir)
	if note_title_is_default(s.title) {
		doc: Note_Doc
		defer note_doc_destroy(&doc)
		if note_doc_load(s.id, &doc, dir) && note_doc_is_blank(&doc) {
			_ = note_move_to_trash(s.id, dir)
			if i := notes_closed_index(nc, s.id); i >= 0 do notes_closed_forget(nc, s.id)
			return false
		}
	}
	if i := notes_closed_index(nc, s.id); i >= 0 {
		t := note_title_is_default(s.title) ? NOTE_UNTITLED : s.title
		delete(nc.items[i].title)
		nc.items[i].title = strings.clone(t)
		return false
	}
	return true
}

// close_session_at hook for a note row. Returns true when the note was blank and its file went to
// the trash (nothing left to undo).
note_on_close :: proc(app: ^App_State, idx: int) -> (discarded: bool) {
	if idx < 0 || idx >= app.agent_count || app.agents[idx].kind != .Note do return false
	a := &app.agents[idx]
	nid := a.note_id_len > 0 ? strings.clone(string(a.note_id_buf[:a.note_id_len]), context.temp_allocator) : ""
	if len(nid) == 0 do return false
	title := a.title_len > 0 ? string(a.title_buf[:a.title_len]) : NOTE_UNTITLED
	if a.note_slot >= 0 && a.note_slot < MAX_NOTE_SESSIONS && app.note_used[a.note_slot] && app.notes[a.note_slot] != nil {
		ed := app.notes[a.note_slot]
		if ed.loaded {
			note_commit_active_field(ed)
			title = ed.doc.title
			if note_doc_is_blank(&ed.doc) {
				ed.dirty = false // nothing to save: the file goes to the trash
				app_note_slot_release(app, a.note_slot)
				a.note_slot = -1
				_ = note_move_to_trash(nid, g_notes_closed.dir)
				notes_closed_forget(&g_notes_closed, nid)
				return true
			}
		}
	}
	notes_closed_add(&g_notes_closed, nid, strings.clone(title, context.temp_allocator))
	return false
}

// Per frame: when the active session changes away from a blank untitled note that is not on screen
// in a split, close it (which trashes it). One short id compare when nothing changed.
notes_discard_blank_on_leave :: proc(app: ^App_State) {
	cur := ""
	if app.active_agent >= 0 && app.active_agent < app.agent_count do cur = agent_id(&app.agents[app.active_agent])
	prev := string(g_note_leave_id[:g_note_leave_len])
	if cur == prev do return
	prev_copy: [96]u8
	pn := copy(prev_copy[:], prev)
	g_note_leave_len = copy(g_note_leave_id[:], cur)
	if pn == 0 do return
	idx := find_agent_idx_by_id(app, string(prev_copy[:pn]))
	if idx < 0 || app.agents[idx].kind != .Note do return
	if si, _ := find_split_for_agent(app, idx); si >= 0 do return
	a := &app.agents[idx]
	if a.note_slot < 0 || a.note_slot >= MAX_NOTE_SESSIONS || !app.note_used[a.note_slot] || app.notes[a.note_slot] == nil do return
	ed := app.notes[a.note_slot]
	if !ed.loaded do return
	note_commit_active_field(ed)
	if !note_doc_is_blank(&ed.doc) do return
	close_session_at(app, idx, false)
	g_note_leave_len = 0
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		g_note_leave_len = copy(g_note_leave_id[:], agent_id(&app.agents[app.active_agent]))
	}
}

// ⌘P rows for closed notes matching `query` (only while typing a query).
notes_closed_palette_append :: proc(query: string, out: ^[48]Cmd_Entry, n_in, reserve: int) -> int {
	n := n_in
	if len(strings.trim_space(query)) == 0 do return n
	notes_closed_load(&g_notes_closed)
	for c, i in g_notes_closed.items {
		if n >= len(out) - reserve do break
		if !contains_ci(c.title, query) do continue
		out[n] = Cmd_Entry{kind = .Open_Closed_Note, agent_idx = -1, label = c.title, search_idx = i}
		n += 1
	}
	return n
}

notes_reopen_closed :: proc(app: ^App_State, i: int) {
	if i < 0 || i >= len(g_notes_closed.items) do return
	id := strings.clone(g_notes_closed.items[i].id, context.temp_allocator)
	title := strings.clone(g_notes_closed.items[i].title, context.temp_allocator)
	notes_closed_forget(&g_notes_closed, id)
	group := -2
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if note_doc_load(id, &doc) {
		if g := note_group_for(app, doc.project_path); g >= 0 do group = g // its own project, as after a relaunch
	}
	_ = create_note_session(app, group, id, title, true)
}
