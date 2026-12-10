package diri

import "core:fmt"
import "core:math"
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
			for c in 0 ..< n do want = max(want, note_table_cell_text_h(cells[c], tg.col_w[c] - NOTE_TBL_PAD_X * 2.0, pt, lh, r == 0, &th))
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
	w: [8]u16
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

	// ⌘A: first selects the text, second selects every block.
	note_focus_block(&ed, 2, false, -1)
	ed.active_field.sel_anchor = 1 // part of the text selected
	_, _ = note_editor_handle_event(&ed, nt_key(.A, MOD_CMD), vp, 2)
	testing.expect(t, !ed.blk.sel_active, "first ⌘A stays in the text")
	_, _ = note_editor_handle_event(&ed, nt_key(.A, MOD_CMD), vp, 2)
	lo, hi, ok = note_bsel_range(&ed)
	testing.expect(t, ok && lo == 0 && hi == 3, "second ⌘A selects all blocks")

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
