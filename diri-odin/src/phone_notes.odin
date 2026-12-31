package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Notes on the phone: one Markdown text, its title as the first `# ` line. The Mac keeps notes as
// blocks, so the version the phone sends back is a fingerprint of that text. A save that didn't
// start from what is on disk now is refused with the current note, and the phone decides.

PHONE_NOTE_MAX :: 1 << 20

@(private = "file")
g_notes_mu: sync.Mutex // one save at a time

phone_notes_closed_free :: proc(nc: ^Notes_Closed) {
	for c in nc.items {
		delete(c.id)
		delete(c.title)
	}
	delete(nc.items)
}

phone_note_markdown :: proc(doc: ^Note_Doc) -> string {
	body := note_doc_to_markdown(doc)
	title := note_title_is_default(doc.title) ? "" : strings.trim_space(doc.title)
	if len(title) == 0 && !strings.has_prefix(body, "# ") do return body
	return fmt.tprintf("# %s\n\n%s", title, body)
}

phone_note_version :: proc(md: string) -> string {
	return fmt.tprintf("%016x", hash.fnv64a(transmute([]u8)md))
}

@(private = "file")
write_note :: proc(sb: ^strings.Builder, doc: ^Note_Doc, md: string, extra := "") {
	strings.write_string(sb, `{"noteId":`)
	phone_json_str(sb, doc.id)
	strings.write_string(sb, `,"title":`)
	phone_json_str(sb, note_title_is_default(doc.title) ? "" : doc.title)
	strings.write_string(sb, `,"markdown":`)
	phone_json_str(sb, md)
	fmt.sbprintf(sb, `,"version":"%s"%s}}`, phone_note_version(md), extra)
}

@(private = "file")
load :: proc(res: ^Phone_Response, id: string, doc: ^Note_Doc) -> bool {
	dir := phone_notes_dir()
	path, ok := note_file_path(id, dir, context.temp_allocator)
	fi, err := os.stat(path, context.temp_allocator)
	if !ok || err != nil {
		phone_error(res, 404, "the note was deleted")
		return false
	}
	if fi.size > 4 * PHONE_NOTE_MAX {
		phone_error(res, 413, "note is too large to open")
		return false
	}
	if !note_doc_load(id, doc, dir) {
		phone_error(res, 500, "couldn't read the note")
		return false
	}
	return true
}

phone_note_read :: proc(res: ^Phone_Response, id: string) {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !load(res, id, &doc) do return
	sb := strings.builder_make(context.temp_allocator)
	write_note(&sb, &doc, phone_note_markdown(&doc))
	phone_ok(res, strings.to_string(sb))
}

// "# Title" and the rest. No title line = no title.
phone_note_split :: proc(md: string) -> (title, body: string) {
	s := strings.trim_left(md, "\n")
	if !strings.has_prefix(s, "# ") && s != "#" do return "", md
	i := strings.index_byte(s, '\n')
	if i < 0 do return strings.trim_space(s[1:]), ""
	return strings.trim_space(s[1:i]), strings.trim_left(s[i:], "\n")
}

@(private = "file")
phone_note_conflict :: proc(res: ^Phone_Response, doc: ^Note_Doc) {
	sb := strings.builder_make(context.temp_allocator)
	write_note(&sb, doc, phone_note_markdown(doc), `,"error":"the note changed on your Mac"`)
	phone_ok(res, strings.to_string(sb))
	res.status = 409
}

phone_note_write :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string) {
	o, ok := phone_body_json(r)
	md, has_md := o["markdown"].(json.String)
	version, has_v := o["version"].(json.String)
	if !ok || !has_md || !has_v {
		phone_error(res, 400, has_md ? "missing version" : "missing markdown")
		return
	}
	if len(md) > PHONE_NOTE_MAX {
		phone_error(res, 413, "note is too large to save")
		return
	}
	sync.mutex_guard(&g_notes_mu)
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	if !load(res, id, &doc) do return
	now := phone_note_markdown(&doc)
	if phone_note_version(now) != string(version) {
		phone_note_conflict(res, &doc)
		return
	}
	title, body := phone_note_split(text_lf(string(md)))
	old := make([dynamic]Note_Block, 0, len(doc.blocks), context.temp_allocator)
	for &b in doc.blocks do append(&old, note_block_clone(&b))
	note_doc_replace_markdown(&doc, body)
	keep_looks(old[:], doc.blocks[:])
	for &b in old do note_block_destroy(&b)
	set_str(&doc.title, len(title) > 0 ? title : NOTE_UNTITLED)
	set_str(&doc.last_editor, "user")
	switch note_doc_write(&doc, phone_notes_dir(), wait = true) {
	case .Saved:
	case .Changed:
		if load(res, id, &doc) do phone_note_conflict(res, &doc)
		return
	case .Busy:
		phone_error(res, 503, "note is busy, try again")
		return
	case .Failed:
		phone_error(res, 500, "couldn't save the note")
		return
	}
	phone_note_tell(id, "note")
	phone_list_changed()
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":"%s","title":`, phone_note_version(phone_note_markdown(&doc)))
	phone_json_str(&sb, title)
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
New_Note :: struct {
	dir, project: string,
}

// A note started on the phone, with what was written so far. The phone names it ("id"), so asking
// again after a lost answer gives the same note. A folder that is gone never costs the note: it is
// kept without a project.
phone_note_new :: proc(o: json.Object, res: ^Phone_Response) {
	once := json_obj_str(o, "id", "")
	if len(once) > 0 && (!journal_jid_ok(once) || len(once) > 40 || strings.contains(once, "..")) {
		phone_error(res, 400, "id must be 3 to 40 letters, digits or dashes")
		return
	}
	if len(strings.trim_space(json_obj_str(o, "host", ""))) > 0 {
		phone_error(res, 400, "notes are kept on your Mac, not on a host")
		return
	}
	md := text_lf(json_obj_str(o, "markdown", ""))
	if len(md) > PHONE_NOTE_MAX {
		phone_error(res, 413, "note is too large to save")
		return
	}
	id := fmt.tprintf("note-%s", once)
	if len(once) == 0 do id = fmt.tprintf("note-%d-%d", diri_now_unix(), time.tick_now()._nsec)
	q: New_Note
	if cwd := strings.trim_space(json_obj_str(o, "cwd", "")); len(cwd) > 0 do q.dir = strings.trim_right(phone_expand_home(cwd), "/")
	if path_abs(q.dir) && os.is_dir(q.dir) {
		reached := phone_on_main(&q, proc(d: ^Daemon, q: ^New_Note) {
			if gi := phone_ensure_group(d, q.dir); gi >= 0 do q.project = strings.clone(d.state.groups[gi].path)
		})
		if !reached {
			phone_unavailable(res)
			return
		}
	}
	defer delete(q.project)

	sync.mutex_guard(&g_notes_mu)
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	dir := phone_notes_dir()
	if path, _ := note_file_path(id, dir); os.is_file(path) {
		if !load(res, id, &doc) do return
	} else {
		title, body := phone_note_split(md)
		if len(title) == 0 do title = phone_clip(strings.trim_space(json_obj_str(o, "title", "")), 200)
		note_doc_init(&doc, id, len(title) > 0 ? title : NOTE_UNTITLED, strings.trim_right(q.project, "/"))
		note_doc_from_markdown(&doc, body)
		switch note_doc_write(&doc, dir, wait = true) {
		case .Saved:
			phone_note_tell(id, "new_note")
			phone_list_changed()
		case .Changed: // The same create request reached another writer first.
			if !load(res, id, &doc) do return
		case .Busy:
			phone_error(res, 503, "note is busy, try again")
			return
		case .Failed:
			phone_error(res, 500, "couldn't save the note")
			return
		}
	}
	row := Phone_Note_Row{id = doc.id, title = phone_note_title(doc.title), project = doc.project_path, created = doc.created_at, updated = doc.updated_at}
	phone_ok(res, phone_note_row(row, 0, context.temp_allocator))
}

@(private = "file")
Note_Told :: struct {
	id, action: string,
}

// The running app gives a new note its row, and an unopened one its new title and age.
@(private = "file")
phone_note_tell :: proc(id, action: string) {
	q := Note_Told{id, action}
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Note_Told) {_ = phone_tell_app(d, q.action, "id", q.id)})
}

// What Markdown can't say (a table's dragged column widths, a folded toggle, a callout's icon) stays
// with the block it belongs to.
@(private = "file")
keep_looks :: proc(old, new: []Note_Block) {
	at := 0
	for &b in new {
		for i in at ..< len(old) {
			a := &old[i]
			same := a.kind == b.kind && (a.text == b.text || (b.kind == .Table && note_table_col_count(a.text) == note_table_col_count(b.text)))
			if !same do continue
			b.col_widths = a.col_widths
			if b.kind == .Toggle do b.collapsed = a.collapsed
			if b.kind == .Callout && len(a.icon) > 0 do set_str(&b.icon, a.icon)
			at = i + 1
			break
		}
	}
}

@(private = "file")
set_str :: proc(dst: ^string, val: string) {
	fresh := strings.clone(val)
	delete(dst^)
	dst^ = fresh
}
