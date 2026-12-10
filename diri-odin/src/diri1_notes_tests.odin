package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// 1.0's notes folder and state.json as 1.0 writes them, with made-up notes.

@(private = "file")
put :: proc(path, body: string) {
	_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(private = "file")
get :: proc(path: string) -> string {
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	return string(data)
}

// A note file, last written at `at`.
@(private = "file")
note10 :: proc(d1, id, front, body: string, at: i64) {
	p := fmt.tprintf("%s/notes/%s.md", d1, id)
	put(p, fmt.tprintf("---\nid: %s\ncreated: 2026-10-05T09:14:21Z\n%s---\n%s", id, front, body))
	_ = os.change_times(p, time.unix(at, 0), time.unix(at, 0))
}

NT_OPEN :: "20261005-091421-ca48"    // under the session s_main
NT_SHUT :: "20261023-000323-3e22"    // its session is gone
NT_OLD :: "20260930-080000-aaaa"     // archived before 1.0 had note sessions
NT_ARCH :: "20261101-120000-bbbb"    // its session is archived
NT_LOOSE :: "20261102-120000-cccc"   // written while 1.0 was not running
NT_SHUT2 :: "20261103-120000-dddd"   // closed, and used in different ways in Odin
NT_SHUT3 :: "20261104-120000-eeee"
NT_SHUT4 :: "20261105-120000-ffff"
NT_T0 :: i64(1_796_000_000)

@(private = "file")
Nt :: struct {
	root, d1, odin, notes: string, // odin = ~/.diri-odin
	proj: string,
	app:  ^App_State,
}

@(private = "file")
nt_begin :: proc(name: string) -> (n: Nt) {
	n.root = fmt.tprintf("/private/tmp/d1n-%s-%d", name, os.get_pid())
	_ = os.remove_all(n.root)
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", n.root)
	n.d1 = fmt.tprintf("%s/Library/Application Support/Dirijor", n.root)
	n.odin = g_test_data_dir
	n.notes = fmt.tprintf("%s/notes", n.odin)
	n.proj = fmt.tprintf("%s/verla", n.root)
	_ = os.make_directory_all(n.proj)
	_ = os.make_directory_all(n.notes)
	notes_closed_reset(&g_notes_closed)

	stamp :: proc(sid, proj: string) -> string {return fmt.tprintf("project: %s\nsession: %s\n", proj, sid)}
	note10(n.d1, NT_OPEN, stamp("s_n1", n.proj), "# Invoice upload \\[plan\\]\n\n- [ ] ask for the PDF\n", NT_T0 - 5 * 86400)
	note10(n.d1, NT_SHUT, stamp("s_n2", n.proj), "# Old checklist\n\nDone.\n", NT_T0 - 40 * 86400)
	note10(n.d1, NT_OLD, "archived: true\n", "# Ancient\n\nText.\n", NT_T0 - 70 * 86400)
	note10(n.d1, NT_ARCH, stamp("s_n3", n.proj), "# Put away\n\nText.\n", NT_T0 - 20 * 86400)
	note10(n.d1, NT_LOOSE, "", "# From the command line\n\nText.\n", NT_T0 - 3 * 86400)
	note10(n.d1, NT_SHUT2, stamp("s_n4", n.proj), "# Second\n\nText.\n", NT_T0 - 41 * 86400)
	note10(n.d1, NT_SHUT3, stamp("s_n5", n.proj), "# Third\n\nText.\n", NT_T0 - 42 * 86400)
	note10(n.d1, NT_SHUT4, stamp("s_n6", n.proj), "# Fourth\n\nText.\n", NT_T0 - 43 * 86400)
	put(fmt.tprintf("%s/state.json", n.d1), nt_state(n.proj))

	n.app = new(App_State)
	n.app.active_agent, n.app.prev_active_agent = -1, -1
	return
}

@(private = "file")
nt_state :: proc(proj: string) -> string {
	ms := (NT_T0 - 86400) * 1000
	note :: proc(sid, note, proj, more: string, ms: i64) -> string {
		return fmt.tprintf(`{{"id":"%s","kind":{{"agent":{{"id":"note"}}}},"cwd":"%s","projectID":"p1","title":"x","titleSource":1,"status":{{"idle":{{}}}},"createdAt":%d,"updatedAt":%d,"noteId":"%s"%s}}`, sid, proj, ms, ms, note, more)
	}
	return fmt.tprintf(`{{"version":1,"projects":[{{"id":"p1","name":"verla","root":"%s"}}],"sessions":[{{"id":"s_main","kind":{{"claudeCode":{{}}}},"cwd":"%s","projectID":"p1","title":"MAIN AGENT","titleSource":1,"status":{{"idle":{{}}}},"createdAt":%d,"updatedAt":%d}},%s,%s]}}`,
		proj, proj, ms, ms,
		note("s_n1", NT_OPEN, proj, `,"parent":"s_main"`, ms),
		note("s_n3", NT_ARCH, proj, fmt.tprintf(`,"archivedAt":%d`, (NT_T0 - 19 * 86400) * 1000), ms))
}

@(private = "file")
nt_end :: proc(n: ^Nt) {
	for k in n.app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(n.app.ui_view.entries)
	for i in 0 ..< MAX_NOTE_SESSIONS do if n.app.note_used[i] do note_editor_destroy(&n.app.notes[i])
	d1_rows_destroy(&n.app.d1_rows)
	free(n.app)
	notes_closed_reset(&g_notes_closed)
	g_test_data_dir = ""
	_ = os.remove_all(n.root)
}

// What launch does with 1.0's notes: the sessions' rows, the notes, then both put together.
@(private = "file")
nt_launch :: proc(n: ^Nt, m: ^D1_Marker) -> int {
	out: D1_Auto
	m.has_seen = true
	w := d1_auto_notes(m, n.d1, "", &out.notes)
	p: Diri1_Prefs
	d1_auto_apply(n.app, m, &out, &p)
	return w
}

@(private = "file")
nt_row :: proc(n: ^Nt, id: string) -> ^Agent_Thread {
	i := find_note_agent_by_id(n.app, fmt.tprintf("diri1-%s", id))
	return i < 0 ? nil : &n.app.agents[i]
}

@(private = "file")
nt_closed :: proc(id: string) -> bool {
	return notes_closed_index(&g_notes_closed, fmt.tprintf("diri1-%s", id)) >= 0
}

@(private = "file")
nt_json :: proc(n: ^Nt, id: string) -> string {return fmt.tprintf("%s/diri1-%s.json", n.notes, id)}

// Beta 2's converter (wl_import_notes at odin-v2.0.0-beta.2), as it was.
@(private = "file")
nt_beta2_import :: proc(n: ^Nt) {
	ents, _ := os.read_all_directory_by_path(fmt.tprintf("%s/notes", n.d1), context.temp_allocator)
	for e in ents {
		if !strings.has_suffix(e.name, ".md") do continue
		stem := strings.trim_suffix(e.name, ".md")
		md := get(e.fullpath)
		title := stem
		if strings.has_prefix(md, "# ") {
			nl := strings.index_byte(md, '\n')
			title = strings.trim_space(md[2:nl < 0 ? len(md) : nl])
			md = nl < 0 ? "" : md[nl + 1:]
		}
		doc: Note_Doc
		note_doc_init(&doc, fmt.tprintf("diri1-%s", stem), title, "")
		note_doc_from_markdown(&doc, md)
		_ = note_doc_save(&doc)
		note_doc_destroy(&doc)
	}
}

@(private = "file")
nt_files :: proc(dir: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	ents, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for e in ents do if e.type == .Regular do fmt.sbprintf(&sb, "%s %d %s\n", e.name, e.modification_time._nsec, get(e.fullpath))
	return strings.to_string(sb)
}

@(test)
test_d1_note_parse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	n := d1_note_parse("---\r\nid: a\r\ncreated: 2026-10-05T09:14:21Z\r\nproject: /w/a:b\r\nsession: s_1\r\n---\r\n\r\n# Ship \\*it\\* `now` **soon** snake_case\r\n\r\nBody\r\n")
	testing.expect_value(t, n.title, "Ship *it* now soon snake_case")
	testing.expect_value(t, strings.trim_space(n.body), "Body")
	testing.expect_value(t, n.project, "/w/a:b")
	testing.expect_value(t, n.session, "s_1")
	testing.expect_value(t, n.created, i64(1_791_191_661))
	testing.expect(t, !n.archived)
	n = d1_note_parse("---\nid: note-1795888355686\ncreated: 1795888355\narchived: true\n---\njust text\n# not a title\n")
	testing.expect_value(t, n.title, "")
	testing.expect_value(t, n.created, i64(1_795_888_355))
	testing.expect(t, n.archived && strings.has_prefix(n.body, "just text"))
	// No front matter, and front matter that never ends: text, as 1.0 reads it.
	testing.expect_value(t, d1_note_parse("# One\nbody").title, "One")
	testing.expect_value(t, d1_note_parse("---\nid: a\n").body, "---\nid: a\n")
	testing.expect_value(t, d1_note_parse("---\nid: a\n---").body, "")
}

@(test)
test_d1_notes_first_import :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	n := nt_begin("notes-first")
	defer nt_end(&n)
	before := nt_files(fmt.tprintf("%s/notes", n.d1))
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	testing.expect_value(t, nt_launch(&n, &m), 8)
	testing.expect_value(t, m.notes_rule, D1_NOTES_RULE)

	// Closed in 1.0: no row, still a note here, found by typing its name.
	for id in ([]string{NT_SHUT, NT_OLD, NT_SHUT2, NT_SHUT3, NT_SHUT4}) {
		testing.expect(t, nt_row(&n, id) == nil && nt_closed(id) && os.exists(nt_json(&n, id)), id)
	}
	found: [48]Cmd_Entry
	testing.expect_value(t, notes_closed_palette_append("old check", &found, 0, 0), 1)
	testing.expect_value(t, found[0].label, "Old checklist")

	// Open in 1.0: its title, project and age; the session it sits under once that has a row.
	a := nt_row(&n, NT_OPEN)
	testing.expect(t, a != nil)
	if a == nil do return
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Invoice upload [plan]")
	testing.expect_value(t, a.sort_ts, NT_T0 - 5 * 86400)
	testing.expect_value(t, n.app.group_count, 1)
	testing.expect_value(t, a.group, 0)
	scan := diri1_scan_dir(n.d1)
	_ = apply_diri1_migration_scan(n.app, &scan)
	diri1_scan_destroy(&scan)
	parent := find_agent_idx_by_id(n.app, d1_row_of(n.app, "s_main"))
	testing.expect(t, parent >= 0)
	a = nt_row(&n, NT_OPEN)
	testing.expect_value(t, string(a.parent_id_buf[:a.parent_id_len]), agent_id(&n.app.agents[parent]))
	sbg_rebuild(n.app, NT_T0)
	testing.expect_value(t, int(n.app.sbg.parent[find_note_agent_by_id(n.app, "diri1-" + NT_OPEN)]), parent)
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	testing.expect(t, note_doc_load("diri1-" + NT_OPEN, &doc))
	testing.expect_value(t, doc.created_at, i64(1_791_191_661))
	testing.expect_value(t, len(doc.blocks), 1)
	testing.expect_value(t, doc.blocks[0].text, "ask for the PDF")

	// Archived there = Settled here. Never shown there yet = open, with no project.
	i := find_note_agent_by_id(n.app, "diri1-" + NT_ARCH)
	testing.expect(t, i >= 0 && sbg_is_settled(n.app, i))
	a = nt_row(&n, NT_LOOSE)
	testing.expect(t, a != nil && a.group < 0)

	// Again, also from the saved record: nothing.
	m2 := diri1_marker_parse(transmute([]u8)diri1_marker_json(&m))
	defer diri1_marker_destroy(&m2)
	testing.expect_value(t, m2.notes_rule, D1_NOTES_RULE)
	testing.expect_value(t, nt_launch(&n, &m2), 0)
	testing.expect_value(t, nt_files(fmt.tprintf("%s/notes", n.d1)), before)

	// Opened again from ⌘P: in its project, and it stays open whatever 1.0 says.
	notes_reopen_closed(n.app, notes_closed_index(&g_notes_closed, "diri1-" + NT_SHUT))
	testing.expect(t, !nt_closed(NT_SHUT) && nt_row(&n, NT_SHUT).group == 0)
	testing.expect_value(t, nt_launch(&n, &m2), 0)
	testing.expect(t, !nt_closed(NT_SHUT) && nt_row(&n, NT_SHUT) != nil)
}

// A beta 2 sidebar: every note open, named after its file, dated when it came over. Then what the
// person did with some of them.
@(test)
test_d1_notes_repair_beta2 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	n := nt_begin("notes-repair")
	defer nt_end(&n)
	// As in VERLA's sidebar: the folder is there because its session came over.
	_ = add_or_select_project_folder(n.app, n.proj)
	nt_beta2_import(&n)
	edit :: proc(id, title, text: string) {
		doc: Note_Doc
		defer note_doc_destroy(&doc)
		_ = note_doc_load(fmt.tprintf("diri1-%s", id), &doc)
		if len(title) > 0 {
			delete(doc.title)
			doc.title = strings.clone(title)
		}
		if len(text) > 0 do _ = note_insert_block(&doc, 0, .Paragraph, text)
		_ = note_doc_save(&doc)
	}
	edit(NT_SHUT2, "Renamed here", "")
	edit(NT_ARCH, "", "Written here")
	put(fmt.tprintf("%s/layout.json", n.odin), fmt.tprintf(`{{"version":1,"splits":[],"active":{{"pane":{{"k":"note","id":"note-diri1-%s"}}}}}}`, NT_SHUT3))
	put(fmt.tprintf("%s/ui-state.json", n.odin), fmt.tprintf(`{{"threads":{{"note-diri1-%s":{{"settled_at":%d}},"note-diri1-%s":{{"viewed_at":5}}}}}}`, NT_SHUT4, NT_T0, NT_SHUT))
	put(fmt.tprintf("%s/.closed", n.notes), "diri1-" + NT_LOOSE + "\n")
	put(fmt.tprintf("%s/diri1_import.json", n.odin), `{"version":1,"prefs":true,"titles":{}}`)

	hydrate_saved_notes_once(n.app) // the sidebar as it is when the new version starts
	testing.expect_value(t, n.app.agent_count, 7)
	a := nt_row(&n, NT_OPEN)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), NT_OPEN)
	was := get(nt_json(&n, NT_OPEN))
	edited, renamed := get(nt_json(&n, NT_ARCH)), get(nt_json(&n, NT_SHUT2))

	m := diri1_marker_load(diri1_marker_path())
	defer diri1_marker_destroy(&m)
	testing.expect_value(t, m.notes_rule, 0)
	testing.expect_value(t, nt_launch(&n, &m), 6)
	testing.expect_value(t, m.notes_rule, D1_NOTES_RULE)

	// Untouched and closed in 1.0: closed here, with its name.
	for id in ([]string{NT_SHUT, NT_OLD}) do testing.expect(t, nt_row(&n, id) == nil && nt_closed(id) && os.exists(nt_json(&n, id)), id)
	testing.expect_value(t, g_notes_closed.items[notes_closed_index(&g_notes_closed, "diri1-" + NT_SHUT)].title, "Old checklist")
	testing.expect(t, strings.contains(get(fmt.tprintf("%s/.closed", n.notes)), "diri1-" + NT_SHUT + "\n"))
	// Untouched and open: the right name, age, project, session and text.
	a = nt_row(&n, NT_OPEN)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Invoice upload [plan]")
	testing.expect_value(t, a.sort_ts, NT_T0 - 5 * 86400)
	testing.expect_value(t, a.group, 0)
	testing.expect_value(t, string(a.parent_id_buf[:a.parent_id_len]), d1_term_id(d1_sid_hash("s_main")))
	testing.expect(t, !strings.contains(get(nt_json(&n, NT_OPEN)), "session: s_n1"))
	// Edited or renamed here: byte for byte as it was, and still open.
	testing.expect_value(t, get(nt_json(&n, NT_ARCH)), edited)
	testing.expect_value(t, get(nt_json(&n, NT_SHUT2)), renamed)
	testing.expect(t, nt_row(&n, NT_ARCH) != nil && nt_row(&n, NT_SHUT2) != nil && !nt_closed(NT_SHUT2))
	// On screen, and settled here: named right, not closed.
	for id in ([]string{NT_SHUT3, NT_SHUT4}) do testing.expect(t, nt_row(&n, id) != nil && !nt_closed(id), id)
	a = nt_row(&n, NT_SHUT3)
	testing.expect_value(t, string(a.title_buf[:a.title_len]), "Third")
	// Closed here though open in 1.0: stays closed.
	testing.expect(t, nt_row(&n, NT_LOOSE) == nil && nt_closed(NT_LOOSE))
	// What was rewritten is kept.
	bak := fmt.tprintf("%s/.before-repair", n.notes)
	testing.expect_value(t, get(fmt.tprintf("%s/diri1-%s.json", bak, NT_OPEN)), was)
	testing.expect_value(t, get(fmt.tprintf("%s/closed", bak)), "diri1-" + NT_LOOSE + "\n")
	testing.expect(t, os.exists(fmt.tprintf("%s/diri1_import.json", bak)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/diri1-%s.json", bak, NT_ARCH)))

	// Opened again, then the next launch; then one whose record was lost. Nothing is undone.
	_ = create_note_session(n.app, -2, "diri1-" + NT_SHUT, "", false)
	after := nt_files(n.notes)
	testing.expect_value(t, nt_launch(&n, &m), 0)
	fresh := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&fresh)
	testing.expect_value(t, nt_launch(&n, &fresh), 0)
	testing.expect(t, nt_row(&n, NT_SHUT) != nil && !nt_closed(NT_SHUT))
	testing.expect_value(t, nt_files(n.notes), after)
}

// Builds between beta 2 and this one recorded the copies they made ("<1.0's text>:<Odin's copy>").
@(test)
test_d1_notes_repair_recorded_copies :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	n := nt_begin("notes-recorded")
	defer nt_end(&n)
	nt_beta2_import(&n)
	sum :: proc(p: string) -> string {
		h := u64(0xcbf29ce484222325)
		for b in transmute([]u8)get(p) do h = (h ~ u64(b)) * 0x100000001b3
		return fmt.tprintf("%016x", h)
	}
	src :: proc(n: ^Nt, id: string) -> string {return sum(fmt.tprintf("%s/notes/%s.md", n.d1, id))}
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	m.seen[strings.clone("n:" + NT_SHUT + ".md")] = fmt.aprintf("%s:%s", src(&n, NT_SHUT), sum(nt_json(&n, NT_SHUT)))
	m.seen[strings.clone("n:" + NT_SHUT2 + ".md")] = fmt.aprintf("%s:", src(&n, NT_SHUT2)) // was there before the record
	m.seen[strings.clone("n:" + NT_SHUT3 + ".md")] = fmt.aprintf("%s:0000000000000000", src(&n, NT_SHUT3)) // not the copy it made
	m.seen[strings.clone("n:" + NT_SHUT4 + ".md")] = fmt.aprintf("%s:%s", src(&n, NT_SHUT4), sum(nt_json(&n, NT_SHUT4)))
	_ = os.remove(nt_json(&n, NT_SHUT4)) // removed in Odin
	_ = nt_launch(&n, &m)
	testing.expect(t, nt_closed(NT_SHUT) && nt_closed(NT_SHUT2))
	testing.expect(t, !nt_closed(NT_SHUT3) && nt_row(&n, NT_SHUT3) != nil)
	testing.expect(t, !nt_closed(NT_SHUT4) && !os.exists(nt_json(&n, NT_SHUT4)))
}

@(test)
test_d1_notes_repair_needs_1_0 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	n := nt_begin("notes-gone")
	defer nt_end(&n)
	nt_beta2_import(&n)
	hydrate_saved_notes_once(n.app)
	was := nt_files(n.notes)
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	// state.json cut short, then gone: which notes were open can't be known.
	put(fmt.tprintf("%s/state.json", n.d1), nt_state(n.proj)[:700])
	testing.expect_value(t, nt_launch(&n, &m), 0)
	_ = os.remove(fmt.tprintf("%s/state.json", n.d1))
	testing.expect_value(t, nt_launch(&n, &m), 0)
	testing.expect_value(t, nt_files(n.notes), was)
	testing.expect(t, m.notes_rule == 0 && n.app.agent_count == 8 && len(g_notes_closed.items) == 0)
	// Back: done now.
	put(fmt.tprintf("%s/state.json", n.d1), nt_state(n.proj))
	testing.expect_value(t, nt_launch(&n, &m), 8)
	testing.expect(t, nt_closed(NT_SHUT) && m.notes_rule == D1_NOTES_RULE)
	// All of 1.0 gone.
	_ = os.remove_all(n.d1)
	was = nt_files(n.notes)
	testing.expect_value(t, nt_launch(&n, &m), 0)
	testing.expect_value(t, nt_files(n.notes), was)
}

// ── A child in another folder ────────────────────────────────────────────────

// VERLA (/w/verla) with MAIN AGENT, its child in /w/verla/site, and two more projects.
@(private = "file")
fam_app :: proc() -> ^App_State {
	app := new(App_State)
	app.sidebar_open = true
	app.sidebar_width = 260
	app.active_agent, app.prev_active_agent = -1, -1
	names := [?]string{"VERLA", "carlas-eu-website", "atlas", "empty"}
	paths := [?]string{"/w/verla", "/w/verla/site", "/w/atlas", "/w/empty"}
	for name, g in names {
		app.groups[g].name_len = copy(app.groups[g].name_buf[:], name)
		app.groups[g].path_len = copy(app.groups[g].path_buf[:], paths[g])
	}
	app.group_count = len(names)
	now := diri_now_unix()
	row :: proc(app: ^App_State, id, title, parent: string, group: int, ts: i64) {
		a := &app.agents[app.agent_count]
		a^ = Agent_Thread{kind = .Terminal, term_agent = .Claude, term_slot = -1, browser_slot = -1, note_slot = -1, group = group, sort_ts = ts}
		a.id_len = copy(a.id_buf[:], id)
		a.title_len = copy(a.title_buf[:], title)
		a.parent_id_len = copy(a.parent_id_buf[:], parent)
		app.agent_count += 1
	}
	row(app, "main", "MAIN AGENT", "", 0, now - 600)
	row(app, "kid", "order-1006-invoice-upload", "main", 1, now - 300)
	row(app, "other", "Weekly numbers", "", 0, now - 7200)
	row(app, "atlas", "Release notes", "", 2, now - 1200)
	return app
}

@(private = "file")
fam_geom :: proc(app: ^App_State) -> Sidebar_Geom {
	lay := compute_shell_layout(640, 560, app.sidebar_side, app.sidebar_width, 1.0, 0.0)
	return compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, 560, lay.sidebar_clip_r)
}

// The listed sessions in order, with "-" for each level under a parent and "#" for a project.
@(private = "file")
fam_list :: proc(app: ^App_State) -> string {
	sg := fam_geom(app)
	sb := strings.builder_make(context.temp_allocator)
	hdr :: proc(app: ^App_State, sg: ^Sidebar_Geom, sb: ^strings.Builder, lo, hi: f32) {
		for g in 0 ..< sg.group_count {
			r := sg.group_hdr_r[g]
			if sg.sbg.folder_vis[g] && r.y >= lo && r.y < hi do fmt.sbprintf(sb, "#%s ", string(app.groups[g].name_buf[:app.groups[g].name_len]))
		}
	}
	at: f32 = -1e9
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .Agent do continue
		hdr(app, &sg, &sb, at, sg.rows[ri].r.y)
		at = sg.rows[ri].r.y
		for _ in 0 ..< sg.sbg.meta[ri].depth do strings.write_byte(&sb, '-')
		fmt.sbprintf(&sb, "%s ", agent_id(&app.agents[sg.rows[ri].agent_idx]))
	}
	hdr(app, &sg, &sb, at, 1e9)
	return strings.trim_space(strings.to_string(sb))
}

@(private = "file")
fam_free :: proc(app: ^App_State) {
	for k in app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(app.ui_view.entries)
	free(app)
}

@(test)
test_sbg_child_of_another_folder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ALL :: "#VERLA main -kid other #atlas atlas"
	app := fam_app()
	defer fam_free(app)
	testing.expect_value(t, fam_list(app), ALL) // no header for the child's folder, none for an empty one

	// The folders in another order, the child's first; and the parent between others of its folder.
	for mv in ([][2]int{{1, 0}, {2, 0}}) do reorder_project_group(app, mv[0], mv[1])
	testing.expect_value(t, fam_list(app), "#atlas atlas #VERLA main -kid other")
	for mv in ([][2]int{{0, 2}, {0, 1}}) do reorder_project_group(app, mv[0], mv[1])
	testing.expect_value(t, fam_list(app), ALL)

	// A child of VERLA's own under a session of atlas: each row once, each project its own.
	app.agents[2].parent_id_len = copy(app.agents[2].parent_id_buf[:], "atlas")
	testing.expect_value(t, fam_list(app), "#VERLA main -kid #atlas atlas -other")
	app.agents[2].parent_id_len = 0

	// Filtered to the child's folder: the parent is out of the list, so the child is at home there.
	sbg_set_scope(app, 1)
	testing.expect_value(t, fam_list(app), "#carlas-eu-website kid")
	sbg_set_scope(app, 0)
	testing.expect_value(t, fam_list(app), "#VERLA main -kid other") // still with its parent
	sbg_set_scope(app, 3)
	testing.expect_value(t, fam_list(app), "#empty") // asked for by the person
	sbg_set_scope(app, -1)

	// Pinned parent: the child goes up with it.
	app.agents[0].pinned = true
	testing.expect_value(t, fam_list(app), "main -kid #VERLA other #atlas atlas")
	app.agents[0].pinned = false

	// Parent settled with a quiet child: both put away. A child that went on since has its folder back.
	sbg_settle(app, 0)
	testing.expect_value(t, fam_list(app), "#VERLA other #atlas atlas")
	app.agents[1].sort_ts = diri_now_unix() + 60
	testing.expect_value(t, fam_list(app), "#VERLA other #carlas-eu-website kid #atlas atlas")
	sbg_unsettle(app, 0)
	testing.expect_value(t, fam_list(app), ALL)
	// The same snoozed, and the child settled by itself.
	sbg_snooze(app, 0, SBG_INDEFINITE)
	app.agents[1].sort_ts = diri_now_unix() + 120
	testing.expect_value(t, fam_list(app), "#VERLA other #carlas-eu-website kid #atlas atlas")
	sbg_wake(app, 0)

	// Child closed: nothing left behind. Parent closed: the child has its folder, header and all.
	kid := app.agents[1]
	close_session_at(app, 1, false)
	testing.expect_value(t, fam_list(app), "#VERLA main other #atlas atlas")
	app.agents[app.agent_count] = kid
	app.agent_count += 1
	testing.expect_value(t, fam_list(app), ALL)
	close_session_at(app, find_agent_idx_by_id(app, "main"), false)
	testing.expect_value(t, fam_list(app), "#VERLA other #carlas-eu-website kid #atlas atlas")
}

// The phone's list nests a note under the same row.
@(test)
test_d1_note_parent_on_phone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: D1_Rows
	defer d1_rows_destroy(&d)
	testing.expect(t, d1_rows_parse(&d, transmute([]u8)string(`{"rows":[{"sid":"s_main","agent":"Claude"},{"sid":"s_host","agent":"Claude","host":"box"},{"sid":"s_dup","agent":"Claude","taken":true,"row":"t-9"}]}`)))
	id :: proc(sid: string) -> string {return d1_term_id(d1_sid_hash(sid))}
	testing.expect_value(t, phone_d1_row_id(&d, id("s_main")), id("s_main"))
	testing.expect_value(t, phone_d1_row_id(&d, id("s_host")), fmt.tprintf("r:%s", id("s_host")))
	testing.expect_value(t, phone_d1_row_id(&d, id("s_dup")), "t-9")
	testing.expect_value(t, phone_d1_row_id(&d, id("s_gone")), "")
	testing.expect_value(t, phone_d1_row_id(&d, "dt0123456789abcdef"), "dt0123456789abcdef")
}

// The beta tester's sidebar with made-up notes, before and after:
// odin test ... -define:D1_NOTES_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_d1_notes_png
// ("before" also needs the old sidebar_g.odin for the empty header.)
D1_NOTES_PNG_OUT :: #config(D1_NOTES_PNG_OUT, "")

@(test)
test_d1_notes_png :: proc(t: ^testing.T) {
	when D1_NOTES_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	n := nt_begin("notes-png")
	defer nt_end(&n)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	_ = os.make_directory_all(D1_NOTES_PNG_OUT)
	_ = os.remove(fmt.tprintf("%s/notes/%s.md", n.d1, NT_LOOSE))
	now := diri_now_unix()
	for title, i in ([]string{"Standup", "Pricing ideas", "Follow-ups", "Shipping rates", "Reading list", "Photo briefs", "Returns"}) {
		note10(n.d1, fmt.tprintf("202610%02d-1015%02d-%04x", i + 6, i * 7, 0xa1f0 + i * 977), fmt.tprintf("project: %s\nsession: s_gone%d\n", n.proj, i), fmt.tprintf("# %s\n\nText.\n", title), now - i64(i + 9) * 86400)
	}
	p := fmt.tprintf("%s/notes/%s.md", n.d1, NT_OPEN)
	_ = os.change_times(p, time.unix(now - 5 * 86400, 0), time.unix(now - 5 * 86400, 0))
	app := fam_app()
	defer fam_free(app)
	free(n.app)
	n.app = app
	defer n.app = new(App_State)
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], n.proj)
	nt_beta2_import(&n)
	hydrate_saved_notes_once(app)
	for i in 0 ..< app.agent_count do if app.agents[i].kind == .Note do app.agents[i].sort_ts = now - 86400 - 60
	draw :: proc(t: ^testing.T, app: ^App_State, name: string) {
		for dark in ([2]bool{true, false}) {
			qcap: i32
			quads := diri_os_headless_quad_buf(&qcap)
			dl := Draw_List{quads = quads, cap = qcap}
			th := theme_build(.Neutral, dark, false)
			sg := fam_geom(app)
			app.sidebar_scroll.content_h = sg.content_h
			draw_rect(&dl, Rect{0, 0, 300, 560}, th.surfaces[0], 0)
			_, _ = draw_sidebar_contents(&dl, &sg, app, &th, size_metrics(app.size_tier), -1, -1, false, 0)
			bg := th.surfaces[0]
			bg[3] = 1
			path := fmt.tprintf("%s/%s-%s.png", D1_NOTES_PNG_OUT, name, dark ? "dark" : "light")
			testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, 300, 560, &bg[0]), "render %s", path)
		}
	}
	draw(t, app, "before")
	// MAIN AGENT's row, under the id its 1.0 session has here.
	mi := find_agent_idx_by_id(app, "main")
	app.agents[mi].id_len = copy(app.agents[mi].id_buf[:], d1_term_id(d1_sid_hash("s_main")))
	ki := find_agent_idx_by_id(app, "kid")
	app.agents[ki].parent_id_len = copy(app.agents[ki].parent_id_buf[:], agent_id(&app.agents[mi]))
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	_ = nt_launch(&n, &m)
	draw(t, app, "after")
}
