package diri

import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
nm_find :: proc(doc: ^Note_Doc, text: string) -> int {
	for &b, i in doc.blocks do if b.text == text do return i
	return -1
}

@(private = "file")
nm_texts :: proc(doc: ^Note_Doc) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for &b in doc.blocks do append(&out, b.text)
	return strings.join(out[:], " | ", context.temp_allocator)
}

// What an agent or the phone does: read the file, change it, write it back.
@(private = "file")
nm_write :: proc(t: ^testing.T, id: string, change: proc(doc: ^Note_Doc)) {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	testing.expect(t, note_doc_load(id, &doc))
	change(&doc)
	testing.expect(t, note_doc_save(&doc))
}

@(private = "file")
nm_set :: proc(s: ^string, v: string) {
	delete(s^)
	s^ = strings.clone(v)
}

@(private = "file")
nm_type :: proc(ed: ^Note_Editor_State, text: string, now: f64) {
	_ = field_append_text(&ed.active_field, text)
	note_mark_dirty(ed, now)
}

@(private = "file")
nm_seed :: proc(t: ^testing.T, id: string, lines: ..string) {
	doc: Note_Doc
	defer note_doc_destroy(&doc)
	note_doc_init(&doc, id, "Launch", "")
	for l, i in lines do _ = note_insert_block(&doc, i, .Todo_Item, l)
	testing.expect(t, note_doc_save(&doc))
}

@(private = "file")
nm_home :: proc() -> string {
	g_test_data_dir = os.make_directory_temp("", "diri-note-merge-*", context.allocator) or_else ""
	return g_test_data_dir
}

@(private = "file")
nm_bye :: proc(dir: string) {
	_ = os.remove_all(dir)
	delete(dir)
	g_test_data_dir = ""
}

// An agent ticks a to-do and adds a line while you are typing in another one: all of it stays.
@(test)
test_note_autosave_keeps_what_an_agent_wrote :: proc(t: ^testing.T) {
	dir := nm_home()
	defer nm_bye(dir)
	nm_seed(t, "n1", "Write the changelog", "Cut the build", "Post it")
	ed := new(Note_Editor_State)
	defer free(ed)
	note_editor_open(ed, "n1")
	defer note_editor_destroy(ed)

	note_focus_block(ed, 2)
	nm_type(ed, " at noon", 10)
	nm_write(t, "n1", proc(doc: ^Note_Doc) {
		doc.blocks[0].checked = true
		nm_set(&doc.blocks[1].text, "Cut the 2.4 build")
		_ = note_insert_block(doc, 1, .Todo_Item, "Link the screenshots")
	})
	note_editor_sync_disk(ed, 10.5)

	disk: Note_Doc
	defer note_doc_destroy(&disk)
	testing.expect(t, note_doc_load("n1", &disk))
	want := "Write the changelog | Link the screenshots | Cut the 2.4 build | Post it at noon"
	testing.expect_value(t, nm_texts(&disk), want)
	testing.expect_value(t, nm_texts(&ed.doc), want)
	testing.expect(t, len(disk.blocks) == 4 && disk.blocks[0].checked, "the tick stays")
	testing.expect_value(t, ed.active_block_idx, 3) // still in the line being typed
	testing.expect_value(t, field_str(&ed.active_field), "Post it at noon")

	// Nothing new on disk: the next save is only what was typed.
	nm_type(ed, "!", 11)
	note_editor_sync_disk(ed, 11.5)
	testing.expect_value(t, nm_find(&ed.doc, "Post it at noon!"), 3)
	testing.expect_value(t, len(ed.doc.blocks), 4)
}

@(test)
test_note_merge_when_both_sides_touch_the_same_place :: proc(t: ^testing.T) {
	dir := nm_home()
	defer nm_bye(dir)
	nm_seed(t, "n2", "one", "two", "three", "four")
	ed := new(Note_Editor_State)
	defer free(ed)
	note_editor_open(ed, "n2")
	defer note_editor_destroy(ed)

	// Both rewrote "one": both versions stay, once each, however often it saves.
	note_focus_block(ed, 0)
	nm_type(ed, " mine", 1)
	nm_write(t, "n2", proc(doc: ^Note_Doc) {nm_set(&doc.blocks[0].text, "one theirs")})
	note_editor_sync_disk(ed, 2)
	nm_type(ed, "!", 3)
	note_editor_sync_disk(ed, 4)
	testing.expect_value(t, nm_texts(&ed.doc), "one mine! | one theirs | two | three | four")

	// They delete two blocks; the one you changed meanwhile stays.
	note_focus_block(ed, 2)
	nm_type(ed, " kept", 5)
	nm_write(t, "n2", proc(doc: ^Note_Doc) {
		for s in ([2]string{"two", "three"}) do if i := nm_find(doc, s); i >= 0 {
			note_block_destroy(&doc.blocks[i])
			ordered_remove(&doc.blocks, i)
		}
	})
	note_editor_sync_disk(ed, 6)
	testing.expect_value(t, nm_texts(&ed.doc), "one mine! | one theirs | two kept | four")

	// Both add a line. They get the same id, and undoing yours must not take theirs.
	entry := note_group_duplicate(&ed.doc, 3, 3)
	note_undo_push(&ed.blk, entry)
	note_mark_dirty(ed, 7)
	nm_write(t, "n2", proc(doc: ^Note_Doc) {_ = note_insert_block(doc, 0, .Paragraph, "from the agent")})
	note_editor_sync_disk(ed, 8)
	testing.expect_value(t, nm_texts(&ed.doc), "from the agent | one mine! | one theirs | two kept | four | four")
	for &a, i in ed.doc.blocks do testing.expect_value(t, note_find_block(&ed.doc, a.id), i) // ids stay unique
	e := ed.blk.undo[len(ed.blk.undo) - 1]
	_, _, _ = note_undo_swap(&ed.doc, e.after[:], e.before[:])
	testing.expect_value(t, nm_texts(&ed.doc), "from the agent | one mine! | one theirs | two kept | four")

	// Reordered here, a new line there.
	mv := note_group_move(&ed.doc, 4, 4, 0)
	note_undo_push(&ed.blk, mv)
	note_mark_dirty(ed, 9)
	nm_write(t, "n2", proc(doc: ^Note_Doc) {_ = note_insert_block(doc, len(doc.blocks), .Paragraph, "last word")})
	note_editor_sync_disk(ed, 10)
	testing.expect_value(t, ed.doc.blocks[0].text, "four")
	testing.expect(t, nm_find(&ed.doc, "last word") >= 0, "their new line stays")
}

// With nothing typed here, the open note follows the file, and the cursor stays in its block.
@(test)
test_note_follows_the_file_when_idle :: proc(t: ^testing.T) {
	dir := nm_home()
	defer nm_bye(dir)
	nm_seed(t, "n3", "one", "two")
	ed := new(Note_Editor_State)
	defer free(ed)
	note_editor_open(ed, "n3")
	defer note_editor_destroy(ed)
	note_focus_block(ed, 1)
	nm_write(t, "n3", proc(doc: ^Note_Doc) {
		_ = note_insert_block(doc, 0, .Paragraph, "zero")
		nm_set(&doc.title, "Launch day")
	})
	note_editor_sync_disk(ed, 1)
	testing.expect_value(t, nm_texts(&ed.doc), "zero | one | two")
	testing.expect_value(t, ed.doc.title, "Launch day")
	testing.expect_value(t, ed.active_block_idx, 2)
	testing.expect(t, !ed.dirty)
}
