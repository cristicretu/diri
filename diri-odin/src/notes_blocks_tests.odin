package diri

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// An editor over an in-memory note (never saved: tests free it without note_editor_destroy).
@(private = "file")
nt_editor :: proc(ed: ^Note_Editor_State, kinds: []Note_Block_Kind, texts: []string) {
	ed^ = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}
	note_doc_init(&ed.doc, "nt-test", "Creators calendar: spec notes", "")
	for k, i in kinds do _ = note_insert_block(&ed.doc, i, k, texts[i])
	ed.loaded = true
}

@(private = "file")
nt_free :: proc(ed: ^Note_Editor_State) {
	note_editor_free_ui(ed)
	note_doc_destroy(&ed.doc)
}

@(private = "file")
nt_texts :: proc(ed: ^Note_Editor_State) -> string {
	parts := make([dynamic]string, 0, len(ed.doc.blocks), context.temp_allocator)
	for b in ed.doc.blocks do append(&parts, b.text)
	return strings.join(parts[:], ",", context.temp_allocator)
}

@(private = "file")
nt_key :: proc(key: Key_Code, mods: u32 = 0) -> Event {
	return Event{kind = .Key_Down, key = key, mods = mods}
}

NT_SPEC_TABLE :: "Rule | Value\nMinimum followers | 1,000 on any one platform\nPayout cap | 50,000 for Experienced, 100,000 for Champion; none for New\nReview window | 14 days after the post goes live, longer for sponsored posts that need legal sign-off\nTiers | New, Experienced, Champion"

@(test)
test_note_table_fit_widths :: proc(t: ^testing.T) {
	out: [4]f32
	// Short label column keeps its content width; the long column takes the rest.
	note_table_fit_widths([]f32{110, 900}, 600, 64, out[:2])
	testing.expect_value(t, out[0], f32(110))
	testing.expect_value(t, out[1], f32(490))
	// Narrow pane: the label column gives way (wraps) at 40% so the value column is not squeezed.
	note_table_fit_widths([]f32{145, 600}, 310, 64, out[:2])
	testing.expect(t, math.abs(out[0] - 124) < 0.01 && math.abs(out[1] - 186) < 0.01, "label capped at 40%")
	// Everything fits: natural widths, spare room to the widest column.
	note_table_fit_widths([]f32{100, 150}, 600, 64, out[:2])
	testing.expect_value(t, out[0], f32(100))
	testing.expect_value(t, out[1], f32(500))
	// Two long columns share in proportion to their content.
	note_table_fit_widths([]f32{800, 400}, 600, 64, out[:2])
	testing.expect(t, math.abs(out[0] - 400) < 0.01 && math.abs(out[1] - 200) < 0.01, "proportional share")
	// Too many columns for the room: minimum widths, wider than the space (the table scrolls).
	note_table_fit_widths([]f32{200, 200, 200, 200}, 160, 64, out[:4])
	sum := out[0] + out[1] + out[2] + out[3]
	testing.expect_value(t, out[0], f32(64))
	testing.expect(t, sum > 160, "overflow scrolls")
}

@(test)
test_note_table_rows_are_as_tall_as_their_wrapped_cells :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	th := theme_build(.Neutral, true, false)
	sm := size_metrics(.Default)
	pt, lh := note_table_text_metrics(sm)
	for avail in ([]f32{700, 320}) {
		tg: Note_Table_Geom
		defer note_table_geom_destroy(&tg)
		note_table_relayout(&tg, NT_SPEC_TABLE, {}, avail, pt, lh, &th)
		testing.expect_value(t, tg.rows, 5)
		testing.expect_value(t, tg.cols, 2)
		// The label column is sized to its labels, not half the table.
		testing.expect(t, tg.col_w[0] < avail * 0.45, "label column stays narrow")
		testing.expect(t, math.abs(tg.col_w[0] + tg.col_w[1] - avail) < 1.0, "table spans the column")
		// Each row is its tallest cell, measured with the drawing layout, plus padding.
		cells: [NOTE_TBL_MAX_COLS]string
		s := NT_SPEC_TABLE
		r := 0
		sum: f32 = 0
		for line in strings.split_lines_iterator(&s) {
			n := note_table_cells(line, cells[:])
			want := lh
			for c in 0 ..< n do want = max(want, note_table_cell_text_h(cells[c], note_table_cell_inner_w(c, tg.col_w[c]), pt, lh, r == 0, &th))
			testing.expect_value(t, tg.row_h[r], math.ceil(want + NOTE_TBL_PAD_Y * 2.0))
			sum += tg.row_h[r]
			r += 1
		}
		testing.expect_value(t, tg.grid_h, sum)
		// The long payout cell wraps, so its row is taller than a one-line row.
		if avail < 400 do testing.expect(t, tg.row_h[2] > lh + NOTE_TBL_PAD_Y * 2.0 + 1.0, "wrapped row grows")
	}
	// Dragged widths win; too wide for the column means the grid is wider than the space.
	tg: Note_Table_Geom
	defer note_table_geom_destroy(&tg)
	w: [NOTE_TBL_MAX_COLS]u16
	w[0], w[1] = 300, 500
	note_table_relayout(&tg, NT_SPEC_TABLE, w, 400, pt, lh, &th)
	testing.expect_value(t, tg.col_w[0], f32(300))
	testing.expect_value(t, tg.total_w, f32(800))
}

@(test)
test_note_table_move_rows_and_columns :: proc(t: ^testing.T) {
	src := "A | B | C\n1 | 2 | 3\n4 | 5 | 6\n7 | 8"
	testing.expect_value(t, note_table_move_row_text(src, 3, 1), "A | B | C\n7 | 8\n1 | 2 | 3\n4 | 5 | 6")
	testing.expect_value(t, note_table_move_row_text(src, 1, 2), "A | B | C\n4 | 5 | 6\n1 | 2 | 3\n7 | 8")
	testing.expect_value(t, note_table_move_col_text(src, 0, 2), "B | C | A\n2 | 3 | 1\n5 | 6 | 4\n8 |  | 7")
	testing.expect_value(t, note_table_move_col_text(src, 2, 0), "C | A | B\n3 | 1 | 2\n6 | 4 | 5\n | 7 | 8")

	b := Note_Block{kind = .Table, text = strings.clone("Rule | Value\nCap | 50")}
	defer note_block_destroy(&b)
	note_table_add_row(&b)
	note_table_add_col(&b)
	testing.expect_value(t, b.text, "Rule | Value | \nCap | 50 | \n |  | ")
	testing.expect_value(t, note_table_col_count(b.text), 3)
}

@(test)
test_note_marquee_hits_every_block_it_touches :: proc(t: ^testing.T) {
	geom: [5]Note_Block_Geom
	for i in 0 ..< 5 do geom[i].block = Rect{100, 50 + f32(i) * 40, 400, 30}
	lo, hi, ok := note_marquee_range(geom[:], Rect{40, 85, 300, 50}, 52, 548)
	testing.expect(t, ok && lo == 1 && hi == 2, "rectangle over blocks 1 and 2 (block 0 ends at 80)")
	lo, hi, ok = note_marquee_range(geom[:], Rect{120, 82, 10, 6}, 52, 548)
	testing.expect(t, !ok, "a rectangle inside a gap touches nothing")
	lo, hi, ok = note_marquee_range(geom[:], Rect{0, 0, 10, 400}, 52, 548)
	testing.expect(t, !ok, "far outside the column touches nothing")
	lo, hi, ok = note_marquee_range(geom[:], Rect{60, 10, 4, 400}, 52, 548)
	testing.expect(t, ok && lo == 0 && hi == 4, "a vertical sweep in the margin takes every block")
}

@(test)
test_note_group_ops_undo_as_one_step :: proc(t: ^testing.T) {
	ed: Note_Editor_State
	nt_editor(&ed, []Note_Block_Kind{.Paragraph, .Bulleted_List, .Bulleted_List, .Paragraph, .Todo_Item, .Paragraph}, []string{"a", "b", "c", "d", "e", "f"})
	defer nt_free(&ed)

	// Delete a range, undo, redo.
	note_bsel_set(&ed, 1, 3)
	testing.expect(t, note_bsel_delete(&ed, 1), "delete")
	testing.expect_value(t, nt_texts(&ed), "a,e,f")
	testing.expect(t, note_editor_undo(&ed, false, 2), "undo")
	testing.expect_value(t, nt_texts(&ed), "a,b,c,d,e,f")
	lo, hi, ok := note_bsel_range(&ed)
	testing.expect(t, ok && lo == 1 && hi == 3, "undo reselects the restored blocks")
	testing.expect(t, note_editor_undo(&ed, true, 3), "redo")
	testing.expect_value(t, nt_texts(&ed), "a,e,f")
	_ = note_editor_undo(&ed, false, 4)

	// Duplicate selects the copies; undo removes exactly them.
	note_bsel_set(&ed, 1, 2)
	testing.expect(t, note_bsel_duplicate(&ed, 5), "duplicate")
	testing.expect_value(t, nt_texts(&ed), "a,b,c,b,c,d,e,f")
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 3 && hi == 4, "copies selected")
	testing.expect(t, ed.doc.blocks[3].id != ed.doc.blocks[1].id, "copies get new ids")
	_ = note_editor_undo(&ed, false, 6)
	testing.expect_value(t, nt_texts(&ed), "a,b,c,d,e,f")

	// Indent only nests list blocks; undo restores their levels.
	note_bsel_set(&ed, 0, 4)
	testing.expect(t, note_bsel_indent(&ed, 1, 7), "indent")
	testing.expect_value(t, ed.doc.blocks[0].indent, 0)
	testing.expect_value(t, ed.doc.blocks[1].indent, 1)
	testing.expect_value(t, ed.doc.blocks[4].indent, 1)
	_ = note_editor_undo(&ed, false, 8)
	testing.expect_value(t, ed.doc.blocks[1].indent, 0)
	testing.expect_value(t, ed.doc.blocks[4].indent, 0)

	// Moving a group down and back.
	testing.expect_value(t, note_group_drop_target(1, 2, 5), 4)
	testing.expect_value(t, note_group_drop_target(1, 2, 0), 0)
	testing.expect_value(t, note_group_drop_target(1, 2, 2), -1)
	note_bsel_set(&ed, 1, 2)
	testing.expect(t, note_bsel_move_to(&ed, 1, 2, 4, true, 9), "move")
	testing.expect_value(t, nt_texts(&ed), "a,d,e,f,b,c")
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 4 && hi == 5, "moved blocks stay selected")
	_ = note_editor_undo(&ed, false, 10)
	testing.expect_value(t, nt_texts(&ed), "a,b,c,d,e,f")

	// An undo entry still applies after an unrelated edit elsewhere (blocks matched by id).
	note_bsel_set(&ed, 4, 5)
	_ = note_bsel_delete(&ed, 11)
	_ = note_insert_block(&ed.doc, 0, .Paragraph, "z")
	_ = note_editor_undo(&ed, false, 12)
	testing.expect_value(t, nt_texts(&ed), "z,a,b,c,d,e,f")

	// Deleting everything leaves one empty paragraph; undo brings the blocks back without it.
	note_bsel_set(&ed, 0, len(ed.doc.blocks) - 1)
	_ = note_bsel_delete(&ed, 13)
	testing.expect_value(t, nt_texts(&ed), "")
	testing.expect_value(t, len(ed.doc.blocks), 1)
	_ = note_editor_undo(&ed, false, 14)
	testing.expect_value(t, nt_texts(&ed), "z,a,b,c,d,e,f")
}

@(test)
test_note_block_selection_keys :: proc(t: ^testing.T) {
	ed: Note_Editor_State
	nt_editor(&ed, []Note_Block_Kind{.Paragraph, .Bulleted_List, .Bulleted_List, .Paragraph}, []string{"one", "two", "three", "four"})
	defer nt_free(&ed)
	vp := Rect{0, 0, 900, 700}

	// Esc in text selects the block being edited.
	note_focus_block(&ed, 1, false, -1)
	_, _ = note_editor_handle_event(&ed, nt_key(.Escape), vp, 1)
	lo, hi, ok := note_bsel_range(&ed)
	testing.expect(t, ok && lo == 1 && hi == 1 && ed.active_block_idx == -1, "Esc selects the block")
	_, _ = note_editor_handle_event(&ed, nt_key(.Escape), vp, 1)
	testing.expect(t, !ed.blk.sel_active, "Esc again clears")

	// ⌘A in a regular line of a multi-block note selects the whole document on the first press.
	note_focus_block(&ed, 2, false, -1)
	ed.active_field.sel_anchor = 1 // part of the text selected
	_, _ = note_editor_handle_event(&ed, nt_key(.A, MOD_CMD), vp, 2)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 3, "first ⌘A inside a line selects all blocks")

	// When nothing is focused, ⌘A also selects all blocks.
	note_bsel_clear(&ed)
	testing.expect_value(t, ed.active_block_idx, -1)
	_, _ = note_editor_handle_event(&ed, nt_key(.A, MOD_CMD), vp, 2)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 3, "⌘A with no block focused selects all blocks")

	// Shift+Down shrinks/extends from the head; plain Down collapses to one block.
	note_bsel_set(&ed, 1, 1)
	_, _ = note_editor_handle_event(&ed, nt_key(.Down, MOD_SHIFT), vp, 3)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 1 && hi == 2, "shift+down extends")

	// Tab indents the selected list blocks as one undo step.
	_, _ = note_editor_handle_event(&ed, nt_key(.Tab), vp, 4)
	testing.expect(t, ed.doc.blocks[1].indent == 1 && ed.doc.blocks[2].indent == 1, "tab indents both")
	_, _ = note_editor_handle_event(&ed, nt_key(.Tab, MOD_SHIFT), vp, 5)
	testing.expect(t, ed.doc.blocks[1].indent == 0 && ed.doc.blocks[2].indent == 0, "shift-tab outdents")

	// ⌘D duplicates, Backspace deletes, typing over a selection is ignored.
	testing.expect(t, note_editor_claims_key(&ed, nt_key(.D, MOD_CMD)), "⌘D belongs to the note while blocks are selected")
	_, _ = note_editor_handle_event(&ed, nt_key(.D, MOD_CMD), vp, 6)
	testing.expect_value(t, nt_texts(&ed), "one,two,three,two,three,four")
	ev := Event{kind = .Text, text_len = 1}
	ev.text[0] = 'x'
	_, _ = note_editor_handle_event(&ed, ev, vp, 7)
	testing.expect_value(t, nt_texts(&ed), "one,two,three,two,three,four")
	_, _ = note_editor_handle_event(&ed, nt_key(.Backspace), vp, 8)
	testing.expect_value(t, nt_texts(&ed), "one,two,three,four")
	testing.expect(t, note_editor_undo_first(&ed), "nothing is being edited: ⌘Z goes to block edits")
	_ = note_editor_undo(&ed, false, 9)
	testing.expect_value(t, nt_texts(&ed), "one,two,three,two,three,four")

	// Markdown for the clipboard covers exactly the selected blocks.
	md := note_blocks_markdown(&ed.doc, 1, 2)
	testing.expect_value(t, md, "- two\n- three")
	testing.expect(t, !note_editor_claims_key(&ed, nt_key(.D, MOD_CMD)) || ed.blk.sel_active, "claims only with a selection")
}

@(private = "file")
nt_frame :: proc(ed: ^Note_Editor_State, dl: ^Draw_List, vp: Rect, th: ^Theme, mx, my: f32) {
	dl.count = 0
	dl.clip = {}
	_, _ = draw_note_editor(dl, ed, vp, th, size_metrics(.Default), mx, my, false, true, 1.0 / 120.0, nil)
	free_all(context.temp_allocator)
}

@(test)
test_note_drag_rectangle_and_table_controls :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	ed: Note_Editor_State
	nt_editor(&ed, []Note_Block_Kind{.Paragraph, .Table, .Paragraph, .Paragraph}, []string{"Intro", NT_SPEC_TABLE, "After", "End"})
	defer nt_free(&ed)
	quads := make([]Quad, 40000)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	th := theme_build(.Neutral, false, false)
	vp := Rect{0, 0, 1000, 900}
	nt_frame(&ed, &dl, vp, &th, -1, -1)

	// The table's position and height do not change while the pointer is on it.
	tb := ed.geom[1].block
	tg := &ed.geom[1].tbl
	bottom := tg.grid_y + tg.grid_h
	nt_frame(&ed, &dl, vp, &th, tb.x + tb.w - 6, bottom - 6)
	testing.expect(t, ed.geom[1].block == tb, "hover does not move or resize the table")
	testing.expect(t, ed.geom[1].add_row.w > 0 && ed.geom[1].add_col.w > 0, "corner hover shows both + bars")
	testing.expect(t, ed.geom[1].add_row.y >= bottom, "add-row bar sits below the grid")
	testing.expect(t, ed.geom[1].add_col.x >= tg.vis.x + tg.vis.w, "add-column bar sits right of the grid")
	nt_frame(&ed, &dl, vp, &th, tb.x + 40, tg.grid_y + tg.row_h[0] + 4)
	testing.expect_value(t, ed.geom[1].add_row.w, f32(0))
	testing.expect_value(t, tg.row_handle_idx, 1)

	// Clicking the bottom bar adds a row; one undo step removes it.
	nt_frame(&ed, &dl, vp, &th, tb.x + 40, bottom + 6)
	ar := ed.geom[1].add_row
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = ar.x + 20, y = ar.y + 5}, vp, 1)
	testing.expect_value(t, note_table_col_count(ed.doc.blocks[1].text), 2)
	testing.expect_value(t, strings.count(ed.doc.blocks[1].text, "\n"), 5)
	_ = note_editor_undo(&ed, false, 2)
	testing.expect_value(t, ed.doc.blocks[1].text, NT_SPEC_TABLE)

	// Dragging a column border stores widths on the block.
	nt_frame(&ed, &dl, vp, &th, -1, -1)
	bx := tg.grid_x + tg.col_w[0]
	by := tg.grid_y + 10
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = bx, y = by}, vp, 3)
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Move, x = bx + 60, y = by}, vp, 3)
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Up, x = bx + 60, y = by}, vp, 3)
	testing.expect(t, math.abs(f32(ed.doc.blocks[1].col_widths[0]) - (tg.col_w[0] + 60)) < 1.5, "first column widened by the drag")
	_ = note_editor_undo(&ed, false, 4)
	testing.expect_value(t, ed.doc.blocks[1].col_widths[0], u16(0))
	nt_frame(&ed, &dl, vp, &th, -1, -1)

	// A drag from the left margin selects every block the rectangle touches.
	b0 := ed.geom[0].block
	b2 := ed.geom[2].block
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = b0.x - 30, y = b0.y + 4}, vp, 5)
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Move, x = b0.x + 50, y = b2.y + 4}, vp, 5)
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Up, x = b0.x + 50, y = b2.y + 4}, vp, 5)
	lo, hi, ok := note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 2, "rectangle selected blocks 0..2")

	// Dragging the grip of a selected block moves the whole group, as one undo step.
	nt_frame(&ed, &dl, vp, &th, b0.x + 20, b0.y + 8)
	h := ed.geom[0].handle
	testing.expect(t, h.w > 0, "grip shown")
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = h.x + 5, y = h.y + 5}, vp, 6)
	b3 := ed.geom[3].block
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Move, x = h.x + 5, y = b3.y + b3.h - 2}, vp, 6)
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Up, x = h.x + 5, y = b3.y + b3.h - 2}, vp, 6)
	testing.expect_value(t, ed.doc.blocks[0].text, "End")
	testing.expect_value(t, ed.doc.blocks[1].text, "Intro")
	_ = note_editor_undo(&ed, false, 7)
	testing.expect_value(t, ed.doc.blocks[0].text, "Intro")
	testing.expect_value(t, ed.doc.blocks[3].text, "End")

	// Shift-click from the block being edited selects the range between.
	nt_frame(&ed, &dl, vp, &th, -1, -1)
	note_bsel_clear(&ed)
	note_focus_block(&ed, 0, false, -1)
	b3 = ed.geom[3].block
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = b3.x + 10, y = b3.y + 5, mods = MOD_SHIFT}, vp, 8)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 3, "shift-click extends")
}

@(test)
test_note_long_note_frame_cost :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if !diri_os_headless_init(2.0, 1.0) do return
	kinds := make([dynamic]Note_Block_Kind, 0, 600)
	texts := make([dynamic]string, 0, 600)
	defer delete(kinds)
	defer delete(texts)
	for i in 0 ..< 600 {
		switch i % 10 {
		case 3:
			append(&kinds, Note_Block_Kind.Table)
			append(&texts, NT_SPEC_TABLE)
		case 5, 6:
			append(&kinds, Note_Block_Kind.Bulleted_List)
			append(&texts, "A list item with **bold** text and a `code` span that runs long enough to wrap in a narrow pane")
		case:
			append(&kinds, Note_Block_Kind.Paragraph)
			append(&texts, "Paragraph text that is long enough to wrap onto a second line in the editor column, like most notes.")
		}
	}
	ed: Note_Editor_State
	nt_editor(&ed, kinds[:], texts[:])
	defer nt_free(&ed)
	quads := make([]Quad, 60000)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	th := theme_build(.Neutral, true, false)
	vp := Rect{0, 0, 1000, 900}
	note_bsel_set(&ed, 20, 40)
	for _ in 0 ..< 3 do nt_frame(&ed, &dl, vp, &th, 300, 400)
	frames :: 240
	samples: [frames]f64
	total: f64
	for f in 0 ..< frames {
		ed.scroll.offset = f32(f % 120) * 37.0
		t0 := time.tick_now()
		nt_frame(&ed, &dl, vp, &th, 300 + f32(f % 7), 400)
		samples[f] = time.duration_milliseconds(time.tick_since(t0))
		total += samples[f]
	}
	defer free_all(context.temp_allocator)
	per_ms := total / frames
	median_ms := perf_median(samples[:])
	// The app ships -o:speed (0.5 ms budget); the default test build is -o:minimal, about 3x slower.
	// The median always gates (perf_gate.odin); the mean, which a preempted frame can move, only
	// in strict runs.
	budget: f64 = ODIN_OPTIMIZATION_MODE == .Speed || ODIN_OPTIMIZATION_MODE == .Aggressive ? 0.5 : 1.5
	testing.expectf(t, median_ms < budget, "long note frame median %.3f ms (budget %.1f)", median_ms, budget)
	if perf_tests_strict() do testing.expectf(t, per_ms < budget, "long note frame %.3f ms (budget %.1f)", per_ms, budget)
	fmt.printf("NT long note (600 blocks, 60 tables): %.3f ms median, %.3f ms mean per frame\n", median_ms, per_ms)
}

@(test)
test_note_fluid_typography_scale_and_spacing :: proc(t: ^testing.T) {
	// Exact Fluid Functionalism 5-role scale (default + compact).
	sm_def := size_metrics(.Default)
	sm_cmp := size_metrics(.Compact)
	ts_def := note_typeset_from_sm(sm_def)
	ts_cmp := note_typeset_from_sm(sm_cmp)

	testing.expect(t, ts_def.display_pt == 28 && ts_def.display_lh == 34, "default display 28/34")
	testing.expect(t, ts_def.title_pt == 16 && ts_def.title_lh == 22, "default title 16/22")
	testing.expect(t, ts_def.subtitle_pt == 14 && ts_def.subtitle_lh == 20, "default subtitle 14/20")
	testing.expect(t, ts_def.body_pt == 13 && ts_def.body_lh == 20, "default body 13/20")
	testing.expect(t, ts_def.caption_pt == 12 && ts_def.caption_lh == 16, "default caption 12/16")

	testing.expect(t, ts_cmp.display_pt == 24 && ts_cmp.display_lh == 30, "compact display 24/30")
	testing.expect(t, ts_cmp.title_pt == 15 && ts_cmp.title_lh == 20, "compact title 15/20")
	testing.expect(t, ts_cmp.subtitle_pt == 13 && ts_cmp.subtitle_lh == 18, "compact subtitle 13/18")
	testing.expect(t, ts_cmp.body_pt == 12 && ts_cmp.body_lh == 18, "compact body 12/18")
	testing.expect(t, ts_cmp.caption_pt == 11 && ts_cmp.caption_lh == 14, "compact caption 11/14")

	// Weights: Bold for H1/Display, Semibold for H2/H3, Regular for Body/Quote, Mono for Code.
	pt, lh, st := note_block_typography(.Heading_1, sm_def)
	testing.expect(t, pt == 28 && lh == 34 && st == .Bold, "H1 = Display Bold")
	pt, lh, st = note_block_typography(.Heading_2, sm_def)
	testing.expect(t, pt == 16 && lh == 22 && st == .Semibold, "H2 = Title Semibold")
	pt, lh, st = note_block_typography(.Heading_3, sm_def)
	testing.expect(t, pt == 14 && lh == 20 && st == .Semibold, "H3 = Subtitle Semibold")
	pt, lh, st = note_block_typography(.Paragraph, sm_def)
	testing.expect(t, pt == 13 && lh == 20 && st == .Regular, "Paragraph = Body Regular")
	pt, lh, st = note_block_typography(.Quote, sm_def)
	testing.expect(t, pt == 13 && lh == 20 && st == .Regular, "Quote = Body Regular")
	pt, lh, st = note_block_typography(.Code_Block, sm_def)
	testing.expect(t, pt == 12 && lh == 16 && st == .Mono, "Code_Block = Caption Mono")
	tpt, tlh := note_table_text_metrics(sm_def)
	testing.expect(t, tpt == 13 && tlh == 20, "Table = Body 13/20")
	tpt, tlh = note_table_text_metrics(sm_cmp)
	testing.expect(t, tpt == 12 && tlh == 18, "Compact table = Body 12/18")

	// Spacing only above blocks: exact default & compact gap ladder.
	testing.expect_value(t, note_block_gap_before(.Paragraph, false, .Paragraph, ts_def), f32(8))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Heading_1, ts_def), f32(24))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Heading_2, ts_def), f32(24))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Heading_3, ts_def), f32(20))
	testing.expect_value(t, note_block_gap_before(.Heading_2, true, .Paragraph, ts_def), f32(8))
	testing.expect_value(t, note_block_gap_before(.Heading_3, true, .Heading_3, ts_def), f32(8))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Paragraph, ts_def), f32(12))
	testing.expect_value(t, note_block_gap_before(.Bulleted_List, true, .Bulleted_List, ts_def), f32(4))
	testing.expect_value(t, note_block_gap_before(.Todo_Item, true, .Todo_Item, ts_def), f32(4))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Divider, ts_def), f32(24))
	testing.expect_value(t, note_block_gap_before(.Divider, true, .Paragraph, ts_def), f32(24))

	testing.expect_value(t, note_block_gap_before(.Paragraph, false, .Paragraph, ts_cmp), f32(4))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Heading_2, ts_cmp), f32(16))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Heading_3, ts_cmp), f32(12))
	testing.expect_value(t, note_block_gap_before(.Heading_2, true, .Paragraph, ts_cmp), f32(4))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Paragraph, ts_cmp), f32(8))
	testing.expect_value(t, note_block_gap_before(.Bulleted_List, true, .Bulleted_List, ts_cmp), f32(4))
	testing.expect_value(t, note_block_gap_before(.Paragraph, true, .Divider, ts_cmp), f32(16))
	testing.expect_value(t, note_block_gap_before(.Divider, true, .Paragraph, ts_cmp), f32(16))

	// Ordered list markers cycle decimal -> lower-alpha -> lower-roman.
	buf: [16]u8
	testing.expect_value(t, note_ordered_marker(buf[:], 3, 0), "3.")
	testing.expect_value(t, note_ordered_marker(buf[:], 2, 1), "b.")
	testing.expect_value(t, note_ordered_marker(buf[:], 4, 2), "iv.")

	// Two solid opaque text colors (never translucent opacity steps).
	for dark in ([]bool{false, true}) {
		th := theme_build(.Neutral, dark, false)
		muted := note_muted_color(&th)
		testing.expect_value(t, muted[3], f32(1.0))
	}

	// Steady tabular digits: "1111" and "8888" share identical width in .Tabular.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	if diri_os_headless_init(2.0, 1.0) {
		w1 := measure_text("1111", 13.0, .Tabular)
		w8 := measure_text("8888", 13.0, .Tabular)
		testing.expectf(t, math.abs(w1 - w8) < 0.25, "tabular digits steady: 1111=%.2f vs 8888=%.2f", w1, w8)
	}
}

@(test)
test_note_typography_rendered_screenshots :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return

	// Exact 1-to-1 document from https://www.fluidfunctionalism.com/docs/typography (Markdown demo).
	ed: Note_Editor_State
	ed = Note_Editor_State{
		active_block_idx  = -1,
		hovered_block_idx = -1,
		drag_src_idx      = -1,
		drag_drop_idx     = -1,
		copied_code_idx   = -1,
	}
	note_doc_init(&ed.doc, "nt-typo", "Getting started with Fluid Functionalism", "")
	defer nt_free(&ed)
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Paragraph, "**Flavors** Radix and Base UI · **Stack** React and Tailwind v4 · **License** MIT")                                                                                                                // 0
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_2, "Setup")                                                                                                                                                                                        // 1
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Install the type scale and the markdown styles", checked = true)                                                                                                                               // 2
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Add a dropdown and a dialog", checked = true)                                                                                                                                                  // 3
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Move every list to fluid hover")                                                                                                                                                               // 4
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Sidebar", checked = true, indent = 1)                                                                                                                                                          // 5
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Command menu", indent = 1)                                                                                                                                                                     // 6
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Todo_Item, "Switch dense screens to compact")                                                                                                                                                              // 7
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_2, "How it moves")                                                                                                                                                                                 // 8
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Paragraph, "Every component animates with **3 spring speeds**, and hover *glides* to the item under your cursor instead of blinking. A label turns `semibold` without moving its neighbors, since `fontWeights` pairs each weight with an optical size. The [motion page](https://fluidfunctionalism.com/docs/motion) has every value.") // 9
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Quote, "No component invents its own timing, so everything moves at the same pace.")                                                                                                                       // 10
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_3, "What you get")                                                                                                                                                                                 // 11
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Bulleted_List, "Components in 2 flavors")                                                                                                                                                                  // 12
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Bulleted_List, "Radix", indent = 1)                                                                                                                                                                        // 13
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Bulleted_List, "Base UI", indent = 1)                                                                                                                                                                      // 14
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Bulleted_List, "A size ladder of 36px and 28px rows")                                                                                                                                                      // 15
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Bulleted_List, "A skill for your coding agent")                                                                                                                                                            // 16
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_3, "Spring speeds")                                                                                                                                                                                // 17
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Table, "Speed | Duration | Used for\nfast | 0.08s | Hover, tooltips, focus rings\nmoderate | 0.16s | Dropdowns and tabs\nslow | 0.24s | Dialogs and drawers")                                             // 18
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_2, "Install")                                                                                                                                                                                      // 19
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Paragraph, "Each piece installs with the shadcn CLI. We planned to ~~ship one big bundle~~ ship one item per component, so you only add what you use:")                                                   // 20
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Code_Block, "# One component\nnpx shadcn@latest add https://www.fluidfunctionalism.com/r/dropdown.json\n\n# The skill for your coding agent\nnpx skills add mickadesign/fluid-functionalism", lang = "bash") // 21
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Heading_3, "Next steps")                                                                                                                                                                                   // 22
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Numbered_List, "Read the craft notes for each component")                                                                                                                                                  // 23
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Numbered_List, "Install the skill")                                                                                                                                                                        // 24
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Numbered_List, "Let it read your stack", indent = 1)                                                                                                                                                       // 25
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Numbered_List, "Fix what it flags", indent = 1)                                                                                                                                                            // 26
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Numbered_List, "Ship it")                                                                                                                                                                                  // 27
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Divider, "")                                                                                                                                                                                               // 28
	_ = note_insert_block(&ed.doc, len(ed.doc.blocks), .Paragraph, "Found a bug? Open an issue on **GitHub**.")                                                                                                                                                    // 29
	ed.loaded = true

	dir := os.get_env("DIRI_NOTES_PNG", context.temp_allocator)
	W :: 792
	H :: 1480
	vp := Rect{0, 0, W, H}
	Variant :: struct { name: string, dark: bool, tier: Size_Tier }
	variants := [?]Variant{
		{"notes-default-dark", true, .Default},
		{"notes-default-light", false, .Default},
		{"notes-compact-light", false, .Compact},
		{"notes-compact-dark", true, .Compact},
	}
	for v in variants {
		diri_os_headless_frame_tick()
		qcap: i32
		qp := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = qp, cap = qcap}
		th := theme_build(.Neutral, v.dark, false)
		sm := size_metrics(v.tier)
		ts := note_typeset_from_sm(sm)
		_, _ = draw_note_editor(&dl, &ed, vp, &th, sm, -1, -1, false, true, 1.0 / 120.0, nil)

		// Verify EVERY single gap in the rendered layout matches Fluid Functionalism 1-to-1!
		testing.expect_value(t, ed.geom[0].block.y - (ed.title_r.y + ed.title_r.h), ts.space_heading)         // H1 -> p: 8 / 4
		testing.expect_value(t, ed.geom[1].block.y - (ed.geom[0].block.y + ed.geom[0].block.h), ts.space_section)    // p -> H2: 24 / 16
		testing.expect_value(t, ed.geom[2].block.y - (ed.geom[1].block.y + ed.geom[1].block.h), ts.space_heading)    // H2 -> todo: 8 / 4
		testing.expect_value(t, ed.geom[3].block.y - (ed.geom[2].block.y + ed.geom[2].block.h), ts.space_item)       // todo -> todo: 4 / 4
		testing.expect_value(t, ed.geom[5].block.y - (ed.geom[4].block.y + ed.geom[4].block.h), ts.space_item)       // todo -> nested todo: 4 / 4
		testing.expect_value(t, ed.geom[8].block.y - (ed.geom[7].block.y + ed.geom[7].block.h), ts.space_section)    // todo -> H2: 24 / 16
		testing.expect_value(t, ed.geom[10].block.y - (ed.geom[9].block.y + ed.geom[9].block.h), ts.space_block)     // p -> quote: 12 / 8
		testing.expect_value(t, ed.geom[11].block.y - (ed.geom[10].block.y + ed.geom[10].block.h), ts.space_subsection) // quote -> H3: 20 / 12
		testing.expect_value(t, ed.geom[12].block.y - (ed.geom[11].block.y + ed.geom[11].block.h), ts.space_heading)  // H3 -> ul: 8 / 4
		testing.expect_value(t, ed.geom[13].block.y - (ed.geom[12].block.y + ed.geom[12].block.h), ts.space_item)    // ul -> nested ul: 4 / 4
		testing.expect_value(t, ed.geom[17].block.y - (ed.geom[16].block.y + ed.geom[16].block.h), ts.space_subsection) // ul -> H3: 20 / 12
		testing.expect_value(t, ed.geom[18].block.y - (ed.geom[17].block.y + ed.geom[17].block.h), ts.space_heading) // H3 -> table: 8 / 4
		testing.expect_value(t, ed.geom[19].block.y - (ed.geom[18].block.y + ed.geom[18].block.h), ts.space_section) // table -> H2: 24 / 16
		testing.expect_value(t, ed.geom[21].block.y - (ed.geom[20].block.y + ed.geom[20].block.h), ts.space_block)   // p -> pre: 12 / 8
		testing.expect_value(t, ed.geom[22].block.y - (ed.geom[21].block.y + ed.geom[21].block.h), ts.space_subsection) // pre -> H3: 20 / 12
		testing.expect_value(t, ed.geom[28].block.y - (ed.geom[27].block.y + ed.geom[27].block.h), ts.space_rule)    // ol -> hr: 24 / 16
		testing.expect_value(t, ed.geom[29].block.y - (ed.geom[28].block.y + ed.geom[28].block.h), ts.space_rule)    // hr -> p: 24 / 16

		path := len(dir) > 0 ? fmt.tprintf("%s/%s.png", dir, v.name) : fmt.tprintf("/tmp/diri-%d-%s.png", os.get_pid(), v.name)
		bg := surface_color(&th, 1)
		bg4 := [4]f32{bg[0], bg[1], bg[2], 1.0}
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg4[0]), v.name)
		data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
		testing.expect(t, len(data) > 1000, "rendered note png")
		if len(dir) == 0 do _ = os.remove(path)
	}
}

@(private = "file")
nt_linux_ctrl_key :: proc(key: Key_Code, extra_mods: u32 = 0) -> Event {
	ev := [1]Event{{kind = .Key_Down, key = key, mods = MOD_CTRL | extra_mods}}
	platform_keys_map(ev[:], false)
	return ev[0]
}

@(test)
test_note_copy_cut_paste_and_select_all :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)

	vp := Rect{0, 0, 900, 700}
	read_clip :: proc() -> string {
		return note_clipboard_text(context.temp_allocator)
	}
	set_clip :: proc(s: string) {
		diri_os_clipboard_set(raw_data(s), i32(len(s)))
	}

	// 1. Copy, cut, paste inside an active block using Ctrl shortcuts mapped via platform_keys_map (Linux/Windows path).
	ed: Note_Editor_State
	nt_editor(&ed, []Note_Block_Kind{.Paragraph, .Code_Block, .Bulleted_List}, []string{"hello world", "fmt.println(1)\nfmt.println(2)", "item"})
	defer nt_free(&ed)

	note_focus_block(&ed, 0, false, -1)
	ed.active_field.sel_anchor = 6 // "world"
	ed.active_field.cursor = 11
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.C), vp, 1)
	testing.expect_value(t, read_clip(), "world")

	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.X), vp, 2)
	testing.expect_value(t, read_clip(), "world")
	testing.expect_value(t, ed.doc.blocks[0].text, "hello ")

	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V), vp, 3)
	testing.expect_value(t, ed.doc.blocks[0].text, "hello world")

	// Copying with no selection copies the whole active block.
	ed.active_field.sel_anchor = -1
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.C), vp, 4)
	testing.expect_value(t, read_clip(), "hello world")

	// 2. Contained blocks (code block, title) select their own text on first Ctrl+A, whole doc on second Ctrl+A.
	note_focus_block(&ed, 1, false, -1)
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.A), vp, 5)
	testing.expect(t, !ed.blk.sel_active, "first Ctrl+A in code block stays inside the code")
	testing.expect_value(t, field_selected_text(&ed.active_field), "fmt.println(1)\nfmt.println(2)")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.A), vp, 6)
	lo, hi, ok := note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 2, "second Ctrl+A in code block selects all blocks")

	// Title: first Ctrl+A selects title text, second selects all blocks.
	note_bsel_clear(&ed)
	ed.active_block_idx = -1
	ed.editing_title = true
	note_set_field_text(&ed.title_field, ed.doc.title, true)
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.A), vp, 7)
	testing.expect(t, !ed.blk.sel_active && ed.editing_title, "first Ctrl+A in title stays in title")
	testing.expect_value(t, field_selected_text(&ed.title_field), "Creators calendar: spec notes")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.C), vp, 7)
	testing.expect_value(t, read_clip(), "Creators calendar: spec notes")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.A), vp, 8)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 2 && !ed.editing_title, "second Ctrl+A in title selects all blocks")

	// 3. Regular line in a multi-block note: first Ctrl+A selects all blocks, Ctrl+C copies markdown, Ctrl+V replaces all blocks.
	note_focus_block(&ed, 2, false, -1)
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.A), vp, 9)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 2, "first Ctrl+A in list line selects whole document")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.C), vp, 10)
	copied_doc := strings.clone(read_clip(), context.temp_allocator)
	testing.expect(t, strings.contains(copied_doc, "hello world") && strings.contains(copied_doc, "fmt.println(1)") && strings.contains(copied_doc, "- item"), "all blocks copied as markdown")

	set_clip("## Rollout\n\n- Linux clipboard\n- Windows clipboard")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V), vp, 11)
	testing.expect(t, !ed.blk.sel_active, "paste clears block selection")
	testing.expect_value(t, len(ed.doc.blocks), 3)
	testing.expect_value(t, ed.doc.blocks[0].kind, Note_Block_Kind.Heading_2)
	testing.expect_value(t, ed.doc.blocks[0].text, "Rollout")
	testing.expect_value(t, ed.doc.blocks[1].kind, Note_Block_Kind.Bulleted_List)
	testing.expect_value(t, ed.doc.blocks[1].text, "Linux clipboard")
	testing.expect_value(t, ed.doc.blocks[2].text, "Windows clipboard")
	testing.expect_value(t, ed.active_block_idx, 2)

	// One undo step restores the original blocks before the paste.
	testing.expect(t, note_editor_undo(&ed, false, 12), "undo block paste")
	testing.expect_value(t, len(ed.doc.blocks), 3)
	testing.expect_value(t, ed.doc.blocks[0].text, "hello world")
	testing.expect_value(t, ed.doc.blocks[1].kind, Note_Block_Kind.Code_Block)
	testing.expect_value(t, ed.doc.blocks[2].text, "item")

	// 4. Multi-line markdown paste into a paragraph splits around cursor cleanly and undoes as one step.
	note_bsel_clear(&ed)
	note_focus_block(&ed, 0, false, 6) // "hello |world"
	set_clip("prefix\n\n- mid\n\nsuffix")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V), vp, 13)
	testing.expect_value(t, ed.doc.blocks[0].text, "hello prefix")
	testing.expect_value(t, ed.doc.blocks[1].kind, Note_Block_Kind.Bulleted_List)
	testing.expect_value(t, ed.doc.blocks[1].text, "mid")
	testing.expect_value(t, ed.doc.blocks[2].text, "suffixworld")
	testing.expect_value(t, ed.active_block_idx, 2)
	testing.expect_value(t, field_cursor(&ed.active_field), len("suffix"))
	testing.expect(t, note_editor_undo(&ed, false, 14), "undo multiline paste")
	testing.expect_value(t, ed.doc.blocks[0].text, "hello world")

	// 5. Ctrl+Shift+V pastes plain inline text without markdown block parsing.
	note_bsel_clear(&ed)
	note_focus_block(&ed, 0, false, -1)
	set_clip(" # raw\n- line")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V, MOD_SHIFT), vp, 15)
	testing.expect_value(t, len(ed.doc.blocks), 3)
	testing.expect_value(t, ed.doc.blocks[0].text, "hello world # raw - line")

	// 6. Large paste (> 4 KiB) is not truncated at 4096 bytes.
	big := strings.repeat("a", 6000, context.temp_allocator)
	set_clip(big)
	note_focus_block(&ed, 1, false, -1)
	field_select_all(&ed.active_field)
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V), vp, 16)
	testing.expect_value(t, len(ed.doc.blocks[1].text), 6000)

	// 7. Paste when no block is focused appends to the note.
	note_bsel_clear(&ed)
	ed.active_block_idx = -1
	set_clip("- appended")
	_, _ = note_editor_handle_event(&ed, nt_linux_ctrl_key(.V), vp, 17)
	testing.expect_value(t, ed.doc.blocks[len(ed.doc.blocks) - 1].kind, Note_Block_Kind.Bulleted_List)
	testing.expect_value(t, ed.doc.blocks[len(ed.doc.blocks) - 1].text, "appended")

	// 8. Single-block note: first Ctrl+A selects the block's text so typing/copying works immediately.
	solo: Note_Editor_State
	nt_editor(&solo, []Note_Block_Kind{.Paragraph}, []string{"only line"})
	defer nt_free(&solo)
	note_focus_block(&solo, 0, false, -1)
	_, _ = note_editor_handle_event(&solo, nt_linux_ctrl_key(.A), vp, 18)
	testing.expect(t, !solo.blk.sel_active, "single-block note first Ctrl+A selects text")
	testing.expect_value(t, field_selected_text(&solo.active_field), "only line")
	_, _ = note_editor_handle_event(&solo, nt_linux_ctrl_key(.A), vp, 19)
	lo, hi, ok = note_bsel_range(&solo)
	testing.expect(t, ok && lo == 0 && hi == 0, "single-block note second Ctrl+A selects block")

	// 9. edit_dispatch (menu/key path) and right-click context menu flags for a Note.
	defer edit_history_reset_all()
	edit_history_reset_all()
	app := new(App_State)
	defer free(app)
	app.agent_count = 1
	app.active_agent = 0
	app.agents[0].data = Note_Data{slot = 0}
	app.note_used[0] = true
	app.notes[0] = &ed
	env := Edit_Env{is_note = true, note_vp = vp}
	note_bsel_set(&ed, 0, 1)
	flags, menu_ok := edit_context_menu_flags(app, env)
	testing.expect(t, menu_ok, "note context menu opens")
	testing.expect(t, (flags & (EDIT_MENU_HAS_SELECTION | EDIT_MENU_EDITABLE | EDIT_MENU_SELECT_ALL)) == (EDIT_MENU_HAS_SELECTION | EDIT_MENU_EDITABLE | EDIT_MENU_SELECT_ALL), "selected blocks enable copy/cut/paste/select all")

	// End-to-end edit_dispatch: Select_All -> Copy -> Paste -> Undo restores cleanly without stale field history.
	note_bsel_clear(&ed)
	note_focus_block(&ed, 0, false, -1)
	edit_observe_event(app, Event{kind = .Text}, env)
	_ = field_append_text(&ed.active_field, "!", false)
	note_commit_active_field(&ed)
	edit_observe_event(app, Event{kind = .Key_Down, key = .A, mods = MOD_CMD}, env)
	testing.expect(t, edit_dispatch(app, .Select_All, env).handled)
	testing.expect(t, ed.blk.sel_active, "edit_dispatch Select_All selects whole note")
	testing.expect(t, edit_dispatch(app, .Copy, env).handled)
	testing.expect(t, strings.contains(read_clip(), "hello world"), "edit_dispatch Copy writes markdown")
	set_clip("replaced note")
	testing.expect(t, edit_dispatch(app, .Paste, env).handled)
	testing.expect_value(t, len(ed.doc.blocks), 1)
	testing.expect_value(t, ed.doc.blocks[0].text, "replaced note")
	testing.expect(t, edit_dispatch(app, .Undo, env).handled)
	testing.expect(t, len(ed.doc.blocks) > 1, "edit_dispatch Undo reverses block paste instead of stale block-0 typing")

	// 10. Code block Copy button writes code to clipboard on all platforms.
	if len(ed.geom) < len(ed.doc.blocks) do resize(&ed.geom, len(ed.doc.blocks))
	ed.block_rect_count = len(ed.doc.blocks)
	ed.geom[1].copy_code = Rect{200, 100, 50, 22}
	set_clip("stale")
	_, _ = note_editor_handle_event(&ed, Event{kind = .Mouse_Down, x = 220, y = 110}, vp, 20)
	testing.expect_value(t, len(read_clip()), 6000)
}

@(test)
test_note_edit_rendered_screenshots :: proc(t: ^testing.T) {
	dir := os.get_env("DIRI_NOTES_EDIT_PNG", context.temp_allocator)
	if len(dir) == 0 do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_clip_test_mu)
	defer sync.mutex_unlock(&g_clip_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)

	W :: 640
	H :: 380
	vp := Rect{0, 0, W, H}
	sm := size_metrics(.Default)

	render_png :: proc(t: ^testing.T, ed: ^Note_Editor_State, vp: Rect, sm: Size_Metrics, dark: bool, path: string) {
		diri_os_headless_frame_tick()
		qcap: i32
		qp := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = qp, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		_, _ = draw_note_editor(&dl, ed, vp, &th, sm, -1, -1, false, true, 1.0 / 120.0, nil)
		bg := surface_color(&th, 1)
		bg4 := [4]f32{bg[0], bg[1], bg[2], 1.0}
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, vp.w, vp.h, &bg4[0]), path)
	}

	make_fixture :: proc(ed: ^Note_Editor_State) {
		ed^ = Note_Editor_State{
			active_block_idx  = -1,
			hovered_block_idx = -1,
			drag_src_idx      = -1,
			drag_drop_idx     = -1,
			copied_code_idx   = -1,
		}
		note_doc_init(&ed.doc, "nt-edit-shot", "Linux release notes", "")
		_ = note_insert_block(&ed.doc, 0, .Paragraph, "Fix clipboard shortcuts and document-wide selection in Notes.")
		_ = note_insert_block(&ed.doc, 1, .Heading_2, "Changes")
		_ = note_insert_block(&ed.doc, 2, .Todo_Item, "Enable copy, cut, and paste on Linux and Windows", checked = true)
		_ = note_insert_block(&ed.doc, 3, .Todo_Item, "Select whole note on Ctrl+A inside a line", checked = false)
		_ = note_insert_block(&ed.doc, 4, .Code_Block, "./build_linux.sh --test\nodin check src -target:windows_amd64", lang = "sh")
		ed.loaded = true
	}

	for dark in ([]bool{true, false}) {
		suf := dark ? "dark" : "light"

		// Shot 1: Single Ctrl+A inside a line (block 3).
		ed1: Note_Editor_State
		make_fixture(&ed1)
		note_focus_block(&ed1, 3, false, -1)
		_, _ = note_editor_handle_event(&ed1, nt_linux_ctrl_key(.A), vp, 1)
		render_png(t, &ed1, vp, sm, dark, fmt.tprintf("%s/ctrl-a-line-%s.png", dir, suf))
		nt_free(&ed1)

		// Shot 2: Paste markdown over selected blocks.
		ed2: Note_Editor_State
		make_fixture(&ed2)
		note_bsel_set(&ed2, 0, len(ed2.doc.blocks) - 1)
		clip_md := "## Verification\n- [x] macOS tests pass\n- [x] Linux and Windows checks pass\n- [x] Paste replaces selected blocks"
		diri_os_clipboard_set(raw_data(clip_md), i32(len(clip_md)))
		_, _ = note_editor_handle_event(&ed2, nt_linux_ctrl_key(.V), vp, 2)
		render_png(t, &ed2, vp, sm, dark, fmt.tprintf("%s/paste-selection-%s.png", dir, suf))
		nt_free(&ed2)

		// Shot 3: Paste multi-line markdown into an empty paragraph.
		ed3: Note_Editor_State
		ed3 = Note_Editor_State{active_block_idx = -1, hovered_block_idx = -1, drag_src_idx = -1, drag_drop_idx = -1, copied_code_idx = -1}
		note_doc_init(&ed3.doc, "nt-paste-para", "Meeting scratchpad", "")
		_ = note_insert_block(&ed3.doc, 0, .Paragraph, "")
		ed3.loaded = true
		note_focus_block(&ed3, 0, false, 0)
		clip_md2 := "## Next steps\n- Run Linux CI\n- Verify X11 clipboard roundtrip\n\n```sh\n./build_linux.sh --test\n```"
		diri_os_clipboard_set(raw_data(clip_md2), i32(len(clip_md2)))
		_, _ = note_editor_handle_event(&ed3, nt_linux_ctrl_key(.V), vp, 3)
		render_png(t, &ed3, vp, sm, dark, fmt.tprintf("%s/paste-multiline-%s.png", dir, suf))
		nt_free(&ed3)
	}

	// Shot 4: Code block two-stage Ctrl+A (first press inside code, second press whole note).
	ed4: Note_Editor_State
	make_fixture(&ed4)
	note_focus_block(&ed4, 4, false, -1)
	_, _ = note_editor_handle_event(&ed4, nt_linux_ctrl_key(.A), vp, 4)
	render_png(t, &ed4, vp, sm, true, fmt.tprintf("%s/ctrl-a-code-1-dark.png", dir))
	_, _ = note_editor_handle_event(&ed4, nt_linux_ctrl_key(.A), vp, 5)
	render_png(t, &ed4, vp, sm, true, fmt.tprintf("%s/ctrl-a-code-2-dark.png", dir))
	nt_free(&ed4)
}
