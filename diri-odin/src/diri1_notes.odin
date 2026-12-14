package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// Diri 1.0's notes as Odin notes. Read-only on the 1.0 side.
//
// A 1.0 note is `notes/<id>.md`: front matter (id, created, project, session, archived), then a
// `# Title` line, then the text. 1.0 stamps the note with the session that shows it and keeps the
// stamp when that session is closed, so:
//
//   open       a session in state.json has this note
//   closed     the stamp names a session that is gone, or the front matter says archived
//   not shown  no stamp: written while 1.0 was not running. 1.0 opens it at its next start.
//
// The open session also says which session the note sits under and whether it was archived. A closed
// note is closed here too: in `.closed`, found by ⌘P like any other.
//
// Odin 2.0 beta 2 took the front matter for text. Its notes are named after their file, dated the
// moment they came over, and all open. They are done again once ("notes" in diri1_import.json):
// only copies never saved since, only while 1.0's files are there and its state.json can be read,
// and only after the copy, `.closed` and the record are in `notes/.before-repair`. A note that is
// on screen, in a split, settled or snoozed keeps its place.

D1_NOTES_RULE :: 2

// Notes written by this rule start here. Beta 2 saved each of its notes once, which made them 2.
D1_NOTE_FIRST_VERSION :: 3

D1_Auto_Note :: struct {
	id:       string, // heap, like the rest
	title:    string,
	project:  string,
	parent:   string, // "d1<hash>", the row of the 1.0 session it sits under
	updated:  i64,
	archived: i64, // archived in 1.0: settled here
	closed:   bool,
	was_here: bool, // Odin had it already
}

D1_Note_Session :: struct {
	sid, parent, cwd: string,
	archived:         i64,
}

// Temp memory.
D1_Note_State :: struct {
	ok:      bool, // state.json was read whole
	by_note: map[string]D1_Note_Session,
	by_sid:  map[string]D1_Note_Session,
}

D1_Note_Md :: struct {
	title, body, project, session: string,
	created:                       i64,
	archived:                      bool,
}

// ── Reading ──────────────────────────────────────────────────────────────────

d1_note_state :: proc(dir: string) -> (st: D1_Note_State) {
	st.by_note = make(map[string]D1_Note_Session, 32, context.temp_allocator)
	st.by_sid = make(map[string]D1_Note_Session, 32, context.temp_allocator)
	root, found, broken := d1_state_read(dir) // diri1_scan_more.odin
	st.ok = found && !broken
	arr, _ := root["sessions"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		if !diri1_is_note_kind_value(o["kind"]) do continue
		s := D1_Note_Session{sid = json_obj_str(o, "id", ""), parent = json_obj_str(o, "parent", ""), cwd = strings.trim_right(json_obj_str(o, "cwd", ""), "/")}
		if diri1_session_is_archived(o) do s.archived = max(diri1_timestamp_to_unix_sec(o, {"archivedAt", "updatedAt"}), 1)
		if id := json_obj_str(o, "noteId", ""); len(id) > 0 do st.by_note[id] = s
		if len(s.sid) > 0 do st.by_sid[s.sid] = s
	}
	return
}

// 1.0's `parse` in diri-notes/markdown.rs. Temp memory, parts of `src`.
d1_note_parse :: proc(src: string) -> (n: D1_Note_Md) {
	md, _ := strings.replace_all(src, "\r\n", "\n", context.temp_allocator)
	if strings.has_prefix(md, "---\n") {
		rest := md[4:]
		front, body := "", ""
		if strings.has_prefix(rest, "---\n") do front, body = "\n", rest[4:]
		else if k := strings.index(rest, "\n---\n"); k >= 0 do front, body = rest[:k], rest[k + 5:]
		else if strings.has_suffix(rest, "\n---") do front, body = rest[:len(rest) - 4], ""
		if len(front) > 0 {
			md = body
			for line in strings.split_lines_iterator(&front) {
				c := strings.index_byte(line, ':')
				if c < 0 do continue
				v := strings.trim_space(line[c + 1:])
				switch strings.trim_space(line[:c]) {
				case "project":  n.project = v
				case "session":  n.session = v
				case "created":  n.created = d1_note_time(v)
				case "archived": n.archived = v == "true"
				}
			}
		}
	}
	for {
		nl := strings.index_byte(md, '\n')
		if nl < 0 || len(strings.trim_space(md[:nl])) > 0 do break
		md = md[nl + 1:]
	}
	if strings.has_prefix(md, "# ") {
		nl := strings.index_byte(md, '\n')
		n.title = d1_note_plain(strings.trim_space(md[2:nl < 0 ? len(md) : nl]))
		md = nl < 0 ? "" : md[nl + 1:]
	}
	n.body = md
	return
}

// "2026-10-05T09:14:21Z", or unix seconds (1.0's iPhone app). 0 when it is neither.
@(private = "file")
d1_note_time :: proc(v: string) -> i64 {
	if t, n := time.rfc3339_to_time_utc(v); n > 0 do return time.to_unix_seconds(t)
	if i, ok := strconv.parse_i64(v); ok && i > 0 do return i
	return 0
}

// A title without its Markdown: 1.0 escapes what it writes, and shows no marks.
@(private = "file")
d1_note_plain :: proc(s: string) -> string {
	sb := strings.builder_make(0, len(s), context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\\' && i + 1 < len(s) && strings.index_byte("\\`*_[]~#-+.>()!|{}", s[i + 1]) >= 0 {
			i += 1
			c = s[i]
		} else if c == '`' {
			continue
		} else if c == '*' && i + 1 < len(s) && s[i + 1] == '*' {
			i += 1
			continue
		}
		strings.write_byte(&sb, c)
	}
	return strings.to_string(sb)
}

// Odin's id for a 1.0 note file.
d1_note_id :: proc(path: string) -> string {
	stem := strings.trim_suffix(path[strings.last_index_byte(path, '/') + 1:], ".md")
	idb := strings.builder_make(context.temp_allocator)
	strings.write_string(&idb, "diri1-")
	for i in 0 ..< len(stem) {
		b := stem[i]
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
		strings.write_byte(&idb, ok ? b : '-')
	}
	id := strings.to_string(idb)
	if len(id) > 120 do id = id[:120]
	return id
}

@(private = "file")
d1_note_hash :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return "", false
	return fmt.tprintf("%016x", hash.fnv64a(data)), true
}

// ── Converting ───────────────────────────────────────────────────────────────

// Writes (or replaces) Odin's copy of the note.
@(private = "file")
d1_note_write :: proc(path: string, md: ^D1_Note_Md, f: ^D1_Auto_Note, dir: string) -> bool {
	doc: Note_Doc
	note_doc_init(&doc, f.id, f.title, f.project)
	defer note_doc_destroy(&doc)
	doc.parent = strings.clone(f.parent)
	note_doc_from_markdown(&doc, d1_note_pictures(path, md.body, dir))
	doc.updated_at = f.updated
	doc.created_at = md.created > 0 ? min(md.created, f.updated) : f.updated
	doc.version = D1_NOTE_FIRST_VERSION
	if v, ok := note_doc_peek_version(f.id, dir); ok do doc.version = max(doc.version, v + 1) // an open editor reloads
	fp, ok := note_file_path(f.id, dir)
	if !ok do return false
	note_ensure_dir(note_resolve_dir(dir))
	sb := strings.builder_make(context.temp_allocator)
	note_doc_to_json(&sb, &doc)
	return diri_atomic_write_file(strings.clone_to_cstring(fp, context.temp_allocator), raw_data(sb.buf), i32(len(sb.buf))) == 0
}

// Pictures pasted into a 1.0 note are files next to it ("assets/<note>/<hash>.png"). Odin's notes
// show no pictures: the files are copied beside Odin's note and the line names the copy.
@(private = "file")
d1_note_pictures :: proc(path, md, dir: string) -> string {
	if !strings.contains(md, "](assets/") do return md
	from := path[:strings.last_index_byte(path, '/')]
	to := fmt.tprintf("%s/diri1-assets", note_resolve_dir(dir))
	sb := strings.builder_make(0, len(md) + 256, context.temp_allocator)
	rest := md
	for {
		k := strings.index(rest, "](assets/")
		if k < 0 do break
		strings.write_string(&sb, rest[:k + 2])
		rest = rest[k + 2:]
		end := strings.index_byte(rest, ')')
		if end < 0 do break
		rel := rest[len("assets/"):end]
		src := fmt.tprintf("%s/assets/%s", from, rel)
		slash := strings.index_byte(rel, '/')
		if !strings.contains(rel, "..") && slash > 0 {
			dst := fmt.tprintf("%s/%s", to, rel)
			_ = os.make_directory_all(fmt.tprintf("%s/%s", to, rel[:slash]))
			if pic, perr := os.read_entire_file_from_path(src, context.temp_allocator); perr == nil && len(pic) <= 32 << 20 && os.write_entire_file(dst, pic) == nil {
				strings.write_string(&sb, dst)
				rest = rest[end:]
			}
		}
	}
	strings.write_string(&sb, rest)
	return strings.to_string(sb)
}

// ── Which notes, and what becomes of each (background thread) ────────────────

// Beta 2's copy, never saved since.
@(private = "file")
d1_note_is_beta_copy :: proc(id, dir: string) -> bool {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	return note_doc_load(id, &doc, dir) && doc.version == 2 && doc.last_editor == "user" && len(doc.project_path) == 0 && len(doc.parent) == 0
}

// Notes in a split or on screen when Odin last ran, and ones settled or snoozed there.
@(private = "file")
d1_notes_in_use :: proc(dir: string) -> (layout: string, views: json.Object) {
	nd := note_resolve_dir(dir)
	base := nd[:strings.last_index_byte(nd, '/')]
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/layout.json", base), context.temp_allocator); err == nil do layout = string(data)
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/ui-state.json", base), context.temp_allocator); err == nil {
		if v, jerr := json.parse(data, allocator = context.temp_allocator); jerr == .None {
			root, _ := v.(json.Object)
			views, _ = root["threads"].(json.Object)
		}
	}
	return
}

@(private = "file")
d1_note_in_use :: proc(id, layout: string, views: json.Object) -> bool {
	if strings.contains(layout, fmt.tprintf(`"note-%s"`, id)) do return true
	v, _ := views[fmt.tprintf("note-%s", id)].(json.Object)
	for k in ([?]string{"settled_at", "snoozed_until", "unsettled_at", "woke_at"}) do if json_obj_i64(v, k, 0) != 0 do return true
	return false
}

// A copy of each of Odin's files a repair is about to change. A file copied before is left as it was.
@(private = "file")
d1_notes_backup :: proc(dir: string, ids: []string) -> bool {
	nd := note_resolve_dir(dir)
	to := fmt.tprintf("%s/.before-repair", nd)
	note_ensure_dir(to)
	copy_one :: proc(from, to: string) -> bool {
		if os.exists(to) do return true
		if !os.exists(from) do return true
		data, err := os.read_entire_file_from_path(from, context.temp_allocator)
		if err != nil do return false
		return diri_atomic_write_file(strings.clone_to_cstring(to, context.temp_allocator), raw_data(data), i32(len(data))) == 0
	}
	if !copy_one(fmt.tprintf("%s/.closed", nd), fmt.tprintf("%s/closed", to)) do return false
	if !copy_one(fmt.tprintf("%s/diri1_import.json", nd[:strings.last_index_byte(nd, '/')]), fmt.tprintf("%s/diri1_import.json", to)) do return false
	for id in ids do if !copy_one(fmt.tprintf("%s/%s.json", nd, id), fmt.tprintf("%s/%s.json", to, id)) do return false
	return true
}

@(private = "file")
D1_Note_Todo :: struct {
	name, path, src: string, // temp
	md:              D1_Note_Md,
	out:             D1_Auto_Note,
	repair:          bool,
}

// Returns how many notes were written; `out` says what each is, for d1_notes_apply.
d1_auto_notes :: proc(m: ^D1_Marker, dir: string, notes_dir := "", out: ^[dynamic]D1_Auto_Note = nil) -> (n: int) {
	ents, err := os.read_all_directory_by_path(fmt.tprintf("%s/notes", dir), context.temp_allocator)
	if err != nil do return
	slice.sort_by(ents, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	st := d1_note_state(dir)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	repairing := m.notes_rule < D1_NOTES_RULE && st.ok
	layout: string
	views: json.Object
	if repairing do layout, views = d1_notes_in_use(notes_dir)
	see :: proc(m: ^D1_Marker, key, val: string) {
		if old, ok := m.seen[key]; ok {
			delete(old)
			m.seen[key] = strings.clone(val)
		} else {
			m.seen[strings.clone(key)] = strings.clone(val)
		}
	}

	todo := make([dynamic]D1_Note_Todo, 0, len(ents), context.temp_allocator)
	for e in ents {
		if e.type != .Regular || !strings.has_suffix(e.name, ".md") || e.name[0] == '.' || e.size > 4 << 20 do continue
		id := d1_note_id(e.name)
		fp := note_file_path(id, notes_dir) or_continue
		src := d1_note_hash(e.fullpath) or_continue
		key := fmt.tprintf("n:%s", e.name)
		rec, seen := m.seen[key]
		have, exists := d1_note_hash(fp)
		k := strings.index_byte(rec, ':')
		as_imported := exists && k >= 0 && rec[k + 1:] == have
		repair := repairing && exists && (as_imported || !seen || (k >= 0 && k + 1 == len(rec))) && d1_note_is_beta_copy(id, notes_dir)
		if !repair {
			if seen {
				if k < 0 || rec[:k] == src || !as_imported do continue // unchanged there, or removed or edited here
			} else if exists || os.exists(fmt.tprintf("%s/.trash/%s.json", note_resolve_dir(notes_dir), id)) {
				see(m, key, fmt.tprintf("%s:", src)) // from before this was recorded, and changed since: leave it alone
				continue
			}
		}
		data, rerr := os.read_entire_file_from_path(e.fullpath, context.temp_allocator)
		if rerr != nil do continue
		t := D1_Note_Todo{name = e.name, path = e.fullpath, src = src, md = d1_note_parse(string(data)), repair = repair}
		s, open := st.by_note[strings.trim_suffix(e.name, ".md")]
		if !open && len(t.md.session) > 0 do s, open = st.by_sid[t.md.session]
		o := &t.out
		o.id, o.title = id, len(t.md.title) > 0 ? t.md.title : NOTE_UNTITLED
		o.updated = time.to_unix_seconds(e.modification_time)
		o.project = strings.trim_right(t.md.project, "/")
		if len(o.project) == 0 do o.project = s.cwd
		if o.project == home do o.project = "" // 1.0 kept notes without a project in the home folder
		if len(s.parent) > 0 do o.parent = d1_term_id(d1_sid_hash(s.parent))
		o.was_here = exists
		if !exists || repair {
			o.archived = s.archived
			o.closed = st.ok && !open && (len(t.md.session) > 0 || t.md.archived)
			if repair && d1_note_in_use(id, layout, views) do o.closed, o.archived = false, 0
		}
		append(&todo, t)
	}

	ids := make([dynamic]string, context.temp_allocator)
	shut := make([dynamic]string, context.temp_allocator)
	for &t in todo {
		if t.repair do append(&ids, t.out.id)
		if t.out.closed do append(&shut, t.out.id)
	}
	ok := len(ids) == 0 || d1_notes_backup(notes_dir, ids[:])
	if !ok do clear(&shut)
	// Closed first: quitting in between must not leave a closed note open.
	notes_closed_append_file(notes_dir, shut[:])
	for &t in todo {
		if t.repair && !ok do continue
		if !d1_note_write(t.path, &t.md, &t.out, notes_dir) {
			ok = false
			continue
		}
		n += 1
		fp, _ := note_file_path(t.out.id, notes_dir)
		now, _ := d1_note_hash(fp)
		see(m, fmt.tprintf("n:%s", t.name), fmt.tprintf("%s:%s", t.src, now))
		if out == nil do continue
		o := t.out
		o.id, o.title, o.project, o.parent = strings.clone(o.id), strings.clone(o.title), strings.clone(o.project), strings.clone(o.parent)
		append(out, o)
	}
	if st.ok && ok do m.notes_rule = D1_NOTES_RULE
	return
}

// ── Into the sidebar (main thread) ───────────────────────────────────────────

// Takes ownership of `list`.
d1_notes_apply :: proc(app: ^App_State, list: ^[dynamic]D1_Auto_Note) {
	if len(list) == 0 {
		delete(list^)
		list^ = nil
		return
	}
	nc := &g_notes_closed
	notes_closed_load(nc)
	shut := false
	for &n in list {
		idx := find_note_agent_by_id(app, n.id)
		if idx >= 0 { // the row was there before: what it shows comes from the new copy
			a := &app.agents[idx]
			a.title_len = set_buf(a.title_buf[:], n.title)
			a.sort_ts = n.updated
			a.term_group_path_len = set_buf(a.term_group_path_buf[:], n.project)
			a.parent_id_len = set_buf(a.parent_id_buf[:], n.parent)
			a.group = -1
			if a.note_slot >= 0 && a.note_slot < MAX_NOTE_SESSIONS && app.note_used[a.note_slot] && app.notes[a.note_slot] != nil && !app.notes[a.note_slot].dirty {
				note_editor_open(app.notes[a.note_slot], n.id)
			}
		}
		if n.closed {
			using_it := idx >= 0 && (app.agents[idx].pinned || is_agent_visible(app, idx))
			if !using_it {
				if si, _ := find_split_for_agent(app, idx); idx >= 0 && si >= 0 do using_it = true
			}
			if using_it {
				notes_closed_forget(nc, n.id)
				n.closed = false
			} else {
				notes_closed_add(nc, n.id, n.title, save = false)
				shut = true
				if idx >= 0 do close_session_at(app, idx, false)
			}
		}
	}
	if shut do notes_closed_save(nc)
	app.notes_hydrated = false
	hydrate_saved_notes_once(app)
	for &n in list {
		idx := find_note_agent_by_id(app, n.id)
		if idx >= 0 && n.archived > 0 do d1_note_settle(app, idx, n.archived)
		// A note new here brings its project along, as a session does.
		if idx >= 0 && !n.was_here && app.agents[idx].group < 0 && len(n.project) > 0 && os.is_directory(n.project) {
			keep := app.new_chat_group
			app.agents[idx].group = add_or_select_project_folder(app, n.project)
			app.new_chat_group = keep
		}
	}
	for &n in list {
		delete(n.id)
		delete(n.title)
		delete(n.project)
		delete(n.parent)
	}
	delete(list^)
	list^ = nil
	sbg_mark_dirty(app, false)
}

// Archived in 1.0 = Settled here, as for sessions (diri1_rows.odin).
@(private = "file")
d1_note_settle :: proc(app: ^App_State, idx: int, at: i64) {
	id := agent_id(&app.agents[idx])
	v, _ := ui_view_get(&app.ui_view, id)
	if v.settled_at != 0 || v.snoozed_until != 0 || v.unsettled_at != 0 do return
	v.settled_at = at
	_ = ui_view_put(&app.ui_view, id, v)
	ui_view_save(app)
}

// Notes whose project or session wasn't in the sidebar yet when their row was made.
d1_notes_place :: proc(app: ^App_State) {
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.kind != .Note do continue
		if a.group < 0 && a.term_group_path_len > 0 do a.group = note_group_for(app, string(a.term_group_path_buf[:a.term_group_path_len]))
		if h, ok := d1_hash_of_row(string(a.parent_id_buf[:a.parent_id_len])); ok {
			// Its 1.0 id until the session has a row; on a host, or already here, that row has another.
			r := d1_row_find(&app.d1_rows, h)
			if r == nil do continue
			if p := d1_row_of(app, r.sid); len(p) > 0 do a.parent_id_len = set_buf(a.parent_id_buf[:], p)
		}
	}
}
