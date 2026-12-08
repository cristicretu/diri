package diri

import "core:fmt"
import "core:os"
import "core:testing"

@(private = "file")
nc_write_note :: proc(dir, id, title, text: string) {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, id, title, "")
	_ = note_insert_block(&doc, 0, .Paragraph, text)
	_ = note_doc_save(&doc, dir)
}

@(test)
test_closed_notes_stay_closed_and_blank_ones_go_to_trash :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/diri_odin_notes_closed_%d", os.get_pid())
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	note_ensure_dir(dir)
	nc_write_note(dir, "n-blank", "Untitled Note", "  ")
	nc_write_note(dir, "n-plan", "Release plan", "Ship it")
	nc_write_note(dir, "n-old", "Old ideas", "Kept")
	nc_write_note(dir, "n-untitled-text", "Untitled note", "has words")

	// Closing records the id on disk.
	nc := Notes_Closed{dir = fmt.aprintf("%s", dir)}
	notes_closed_add(&nc, "n-old", "Old ideas")
	notes_closed_reset(&nc)

	// Next launch: closed and blank notes get no row; the blank one is in .trash, not deleted.
	nc = Notes_Closed{dir = fmt.aprintf("%s", dir)}
	defer notes_closed_reset(&nc)
	kept := make(map[string]bool, context.temp_allocator)
	for s in notes_list_summaries(dir, context.temp_allocator) {
		if notes_hydrate_keep(&nc, s, dir) do kept[s.id] = true
	}
	testing.expect(t, kept["n-plan"] && kept["n-untitled-text"], "notes with content open")
	testing.expect(t, !kept["n-old"], "closed note stays closed")
	testing.expect(t, !kept["n-blank"], "blank untitled note is not reopened")
	testing.expect(t, !os.exists(fmt.tprintf("%s/n-blank.json", dir)), "blank note left the notes dir")
	testing.expect(t, os.exists(fmt.tprintf("%s/.trash/n-blank.json", dir)), "blank note kept in .trash")

	// Still findable in ⌘P by title; opening it takes it off the closed list.
	out: [48]Cmd_Entry
	saved := g_notes_closed
	g_notes_closed = nc
	n := notes_closed_palette_append("old", &out, 0, 0)
	g_notes_closed = saved
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0].label, "Old ideas")
	testing.expect_value(t, out[0].kind, Cmd_Item_Kind.Open_Closed_Note)
	notes_closed_forget(&nc, "n-old")
	nc2 := Notes_Closed{dir = fmt.aprintf("%s", dir)}
	defer notes_closed_reset(&nc2)
	notes_closed_load(&nc2)
	testing.expect_value(t, notes_closed_index(&nc2, "n-old"), -1)

	// Blank means untitled and no text anywhere.
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, "x", "Untitled", "")
	_ = note_insert_block(&doc, 0, .Paragraph, "")
	testing.expect(t, note_doc_is_blank(&doc), "empty untitled")
	_ = note_insert_block(&doc, 1, .Divider, "")
	testing.expect(t, !note_doc_is_blank(&doc), "a divider is content")
}

@(test)
test_closing_a_note_row_records_it_and_drops_its_pane :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/diri_odin_notes_close_row_%d", os.get_pid())
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	note_ensure_dir(dir)
	saved := g_notes_closed
	g_notes_closed = Notes_Closed{dir = fmt.aprintf("%s", dir)}
	defer {
		notes_closed_reset(&g_notes_closed)
		g_notes_closed = saved
	}

	app := new(App_State)
	defer free(app)
	a := &app.agents[0]
	a^ = Agent_Thread{kind = .Note, term_slot = -1, browser_slot = -1, note_slot = -1, group = -1}
	nid := "n-row"
	copy(a.note_id_buf[:], nid)
	a.note_id_len = len(nid)
	aid := fmt.bprintf(a.id_buf[:], "note-%s", nid)
	a.id_len = len(aid)
	copy(a.title_buf[:], "Spec")
	a.title_len = 4
	app.agent_count = 1
	app.active_agent = 0

	close_session_at(app, 0)
	testing.expect_value(t, app.agent_count, 0)
	testing.expect(t, notes_closed_index(&g_notes_closed, "n-row") >= 0, "closed id recorded")
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.closed", dir), context.temp_allocator)
	testing.expect(t, err == nil && string(data) == "n-row\n", "persisted for the next launch")
	// layout.json panes resolve only sessions that exist, so a closed note's pane is dropped.
	testing.expect_value(t, find_agent_idx_by_id(app, "note-n-row"), -1)

	// Opening it again (palette, agent, undo close) forgets the closed mark.
	notes_closed_forget(&g_notes_closed, "n-row")
	testing.expect_value(t, notes_closed_index(&g_notes_closed, "n-row"), -1)
}
