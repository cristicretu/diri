package diri

import "core:strings"

// ── Notes: block selection, group operations and their undo ─────────────────
//
// Blocks are selected as one contiguous range (anchor..head), the way a drag rectangle, shift-click
// and ⌘A all produce it. Selected blocks get one tinted region; Delete, ⌘C/⌘X, ⌘D, Tab/⇧Tab and
// dragging any selected block's grip act on the whole range.
//
// Undo for structural edits keeps clones of the affected blocks before and after, matched by block
// id rather than index, so an entry still undoes correctly after unrelated edits elsewhere. Text
// typing keeps its own per-field history (edit_commands.odin); ⌘Z tries that first while a block is
// being edited and falls back to these entries.

NOTE_UNDO_MAX :: 64
NOTE_PRESS_SLOP :: f32(4.0)

Note_Block_At :: struct {
	idx:     int,
	prev_id: string,     // owned: the block right before this one when recorded ("" = first)
	blk:     Note_Block, // owned clone
}

// Clone of block i with its position, for an undo entry.
note_block_at :: proc(doc: ^Note_Doc, i: int) -> Note_Block_At {
	return Note_Block_At{
		idx     = i,
		prev_id = i > 0 ? strings.clone(doc.blocks[i - 1].id) : "",
		blk     = note_block_clone(&doc.blocks[i]),
	}
}

@(private = "file")
note_block_at_destroy :: proc(a: ^Note_Block_At) {
	delete(a.prev_id)
	note_block_destroy(&a.blk)
}

Note_Undo_Entry :: struct {
	before: [dynamic]Note_Block_At, // ascending idx
	after:  [dynamic]Note_Block_At, // ascending idx
}

Note_Press_Kind :: enum u8 {
	None,
	Empty, // margin, gap or space below the blocks
	Block, // inside a block's text: becomes a block selection once the pointer leaves that block
}

Note_Table_Op_Kind :: enum u8 {
	None,
	Resize,
	Move_Row,
	Move_Col,
}

Note_Table_Op :: struct {
	kind:    Note_Table_Op_Kind,
	block:   int,
	index:   int, // column being resized, or row / column being moved
	target:  int, // drop position for moves
	start_x: f32,
	start_w: f32,
	before:  Note_Block, // owned clone, for one undo step when the gesture ends
}

Note_Block_Ui :: struct {
	sel_active:  bool,
	sel_anchor:  int,
	sel_head:    int,
	press:       Note_Press_Kind,
	press_x:     f32,
	press_cy:    f32, // content y (screen y + scroll offset), so autoscroll keeps the anchor in place
	press_block: int,
	marquee:     bool,
	cur_x:       f32,
	cur_y:       f32,
	drag_lo:     int, // blocks moved by the grip drag in progress
	drag_hi:     int,
	undo:        [dynamic]Note_Undo_Entry,
	redo:        [dynamic]Note_Undo_Entry,
	tbl_op:      Note_Table_Op,
}

// ── Block clones and undo entries ────────────────────────────────────────────

note_block_clone :: proc(b: ^Note_Block) -> Note_Block {
	out := b^
	out.id = strings.clone(b.id)
	out.text = strings.clone(b.text)
	out.detail = strings.clone(b.detail)
	out.lang = strings.clone(b.lang)
	out.icon = strings.clone(b.icon)
	return out
}

note_undo_entry_destroy :: proc(e: ^Note_Undo_Entry) {
	for &a in e.before do note_block_at_destroy(&a)
	for &a in e.after do note_block_at_destroy(&a)
	delete(e.before)
	delete(e.after)
	e^ = {}
}

note_undo_stack_clear :: proc(s: ^[dynamic]Note_Undo_Entry) {
	for &e in s do note_undo_entry_destroy(&e)
	clear(s)
}

note_block_ui_destroy :: proc(u: ^Note_Block_Ui) {
	note_undo_stack_clear(&u.undo)
	note_undo_stack_clear(&u.redo)
	delete(u.undo)
	delete(u.redo)
	if u.tbl_op.kind != .None do note_block_destroy(&u.tbl_op.before)
	u^ = {}
}

note_undo_push :: proc(u: ^Note_Block_Ui, e: Note_Undo_Entry) {
	e := e
	if len(e.before) == 0 && len(e.after) == 0 {
		note_undo_entry_destroy(&e)
		return
	}
	note_undo_stack_clear(&u.redo)
	if len(u.undo) >= NOTE_UNDO_MAX {
		note_undo_entry_destroy(&u.undo[0])
		ordered_remove(&u.undo, 0)
	}
	append(&u.undo, e)
}

// Removes the blocks named by `remove` (by id), then inserts clones of `insert` in ascending order,
// each right after the block that preceded it when recorded (its old index when that block is gone).
// Returns the range the inserted blocks occupy.
note_undo_swap :: proc(doc: ^Note_Doc, remove, insert: []Note_Block_At) -> (lo, hi: int, ok: bool) {
	for &a in remove {
		if i := note_find_block(doc, a.blk.id); i >= 0 {
			note_block_destroy(&doc.blocks[i])
			ordered_remove(&doc.blocks, i)
		}
	}
	lo, hi = max(int), -1
	for &a in insert {
		pos := clamp(a.idx, 0, len(doc.blocks))
		if len(a.prev_id) == 0 {
			pos = 0
		} else if p := note_find_block(doc, a.prev_id); p >= 0 {
			pos = p + 1
		}
		inject_at(&doc.blocks, pos, note_block_clone(&a.blk))
		lo = min(lo, pos)
		hi = max(hi, pos)
	}
	doc.updated_at = diri_now_unix()
	return lo, hi, hi >= 0
}

// One table (or other single-block) edit as an undo entry: `before` is an owned clone taken before
// the edit; ownership moves into the entry.
note_block_edit_entry :: proc(doc: ^Note_Doc, idx: int, before: Note_Block) -> Note_Undo_Entry {
	e: Note_Undo_Entry
	at := note_block_at(doc, idx)
	note_block_destroy(&at.blk)
	at.blk = before
	append(&e.before, at)
	append(&e.after, note_block_at(doc, idx))
	return e
}

// ── Group operations on a contiguous range (pure on the document) ───────────

note_group_delete :: proc(doc: ^Note_Doc, lo, hi: int) -> (e: Note_Undo_Entry) {
	if doc == nil || lo < 0 || hi >= len(doc.blocks) || lo > hi do return
	for i in lo ..= hi do append(&e.before, note_block_at(doc, i))
	for i := hi; i >= lo; i -= 1 {
		note_block_destroy(&doc.blocks[i])
		ordered_remove(&doc.blocks, i)
	}
	if len(doc.blocks) == 0 {
		_ = note_insert_block(doc, 0, .Paragraph, "")
		append(&e.after, note_block_at(doc, 0))
	}
	doc.updated_at = diri_now_unix()
	return
}

note_group_duplicate :: proc(doc: ^Note_Doc, lo, hi: int) -> (e: Note_Undo_Entry) {
	if doc == nil || lo < 0 || hi >= len(doc.blocks) || lo > hi do return
	n := hi - lo + 1
	for k in 0 ..< n {
		cp := note_block_clone(&doc.blocks[lo + k])
		delete(cp.id)
		cp.id = note_next_block_id(doc)
		cp.chat = {}
		inject_at(&doc.blocks, hi + 1 + k, cp)
		append(&e.after, note_block_at(doc, hi + 1 + k))
	}
	doc.updated_at = diri_now_unix()
	return
}

// Tab / ⇧Tab over a range: only list and to-do blocks nest, as with a single block.
note_group_indent :: proc(doc: ^Note_Doc, lo, hi, delta: int) -> (e: Note_Undo_Entry) {
	if doc == nil || lo < 0 || hi >= len(doc.blocks) || lo > hi do return
	for i in lo ..= hi {
		b := &doc.blocks[i]
		if b.kind != .Bulleted_List && b.kind != .Numbered_List && b.kind != .Todo_Item do continue
		ni := clamp(b.indent + delta, 0, 4)
		if ni == b.indent do continue
		append(&e.before, note_block_at(doc, i))
		b.indent = ni
		append(&e.after, note_block_at(doc, i))
	}
	if len(e.after) > 0 do doc.updated_at = diri_now_unix()
	return
}

// Moves blocks lo..hi so the first lands at `new_lo` (an index in the resulting document).
note_group_move :: proc(doc: ^Note_Doc, lo, hi, new_lo: int) -> (e: Note_Undo_Entry) {
	if doc == nil || lo < 0 || hi >= len(doc.blocks) || lo > hi do return
	n := hi - lo + 1
	dst := clamp(new_lo, 0, len(doc.blocks) - n)
	if dst == lo do return
	for i in lo ..= hi do append(&e.before, note_block_at(doc, i))
	moved: [64]Note_Block
	heap_moved: [dynamic]Note_Block
	defer delete(heap_moved)
	tmp: []Note_Block
	if n <= len(moved) {
		copy(moved[:n], doc.blocks[lo:hi + 1])
		tmp = moved[:n]
	} else {
		resize(&heap_moved, n)
		copy(heap_moved[:], doc.blocks[lo:hi + 1])
		tmp = heap_moved[:]
	}
	remove_range(&doc.blocks, lo, hi + 1)
	for k in 0 ..< n do inject_at(&doc.blocks, dst + k, tmp[k])
	for k in 0 ..< n do append(&e.after, note_block_at(doc, dst + k))
	doc.updated_at = diri_now_unix()
	return
}

// Final index of the moved range's first block for a drop at `drop` (the existing index the drop
// line sits at), or -1 when the drop lands inside the range itself.
note_group_drop_target :: proc(lo, hi, drop: int) -> int {
	if drop < lo do return drop
	if drop > hi do return drop - (hi - lo)
	return -1
}

note_blocks_markdown :: proc(doc: ^Note_Doc, lo, hi: int, allocator := context.temp_allocator) -> string {
	if doc == nil || lo < 0 || hi >= len(doc.blocks) || lo > hi do return ""
	sub: Note_Doc
	sub.blocks = make([dynamic]Note_Block, 0, hi - lo + 1, context.temp_allocator)
	for i in lo ..= hi do append(&sub.blocks, doc.blocks[i])
	return note_doc_to_markdown(&sub, allocator)
}

// Blocks a selection rectangle touches: every block whose vertical span overlaps the rectangle,
// provided the rectangle reaches the text column or its margins (band_x0..band_x1).
note_marquee_range :: proc(geom: []Note_Block_Geom, sel: Rect, band_x0, band_x1: f32) -> (lo, hi: int, ok: bool) {
	if sel.x > band_x1 || sel.x + sel.w < band_x0 do return 0, 0, false
	lo, hi = -1, -1
	for g, i in geom {
		br := g.block
		if br.h <= 0 do continue
		if sel.y <= br.y + br.h && sel.y + sel.h >= br.y {
			if lo < 0 do lo = i
			hi = i
		} else if lo >= 0 && br.y > sel.y + sel.h {
			break
		}
	}
	return lo, hi, lo >= 0
}

// ── Editor-level selection state ─────────────────────────────────────────────

note_bsel_range :: proc(ed: ^Note_Editor_State) -> (lo, hi: int, ok: bool) {
	u := &ed.blk
	if !u.sel_active do return 0, 0, false
	n := len(ed.doc.blocks)
	if n == 0 do return 0, 0, false
	a := clamp(u.sel_anchor, 0, n - 1)
	h := clamp(u.sel_head, 0, n - 1)
	return min(a, h), max(a, h), true
}

note_bsel_contains :: proc(ed: ^Note_Editor_State, idx: int) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	return ok && idx >= lo && idx <= hi
}

note_bsel_set :: proc(ed: ^Note_Editor_State, anchor, head: int) {
	if len(ed.doc.blocks) == 0 do return
	note_commit_active_field(ed)
	ed.active_block_idx = -1
	ed.editing_detail = false
	ed.editing_title = false
	ed.slash.open = false
	n := len(ed.doc.blocks)
	ed.blk.sel_active = true
	ed.blk.sel_anchor = clamp(anchor, 0, n - 1)
	ed.blk.sel_head = clamp(head, 0, n - 1)
}

note_bsel_clear :: proc(ed: ^Note_Editor_State) {
	ed.blk.sel_active = false
}

@(private = "file")
note_apply_entry :: proc(ed: ^Note_Editor_State, e: Note_Undo_Entry, elapsed_sec: f64) -> bool {
	e := e
	if len(e.before) == 0 && len(e.after) == 0 {
		note_undo_entry_destroy(&e)
		return false
	}
	note_undo_push(&ed.blk, e)
	note_mark_dirty(ed, elapsed_sec)
	return true
}

// Group ops on the current selection (keyboard and menu share these).
note_bsel_delete :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	if !ok do return false
	note_commit_active_field(ed)
	ed.active_block_idx = -1
	note_bsel_clear(ed)
	return note_apply_entry(ed, note_group_delete(&ed.doc, lo, hi), elapsed_sec)
}

note_bsel_duplicate :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	if !ok do return false
	if !note_apply_entry(ed, note_group_duplicate(&ed.doc, lo, hi), elapsed_sec) do return false
	n := hi - lo + 1
	note_bsel_set(ed, hi + 1, hi + n)
	return true
}

note_bsel_indent :: proc(ed: ^Note_Editor_State, delta: int, elapsed_sec: f64) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	if !ok do return false
	return note_apply_entry(ed, note_group_indent(&ed.doc, lo, hi, delta), elapsed_sec)
}

note_bsel_move_to :: proc(ed: ^Note_Editor_State, lo, hi, new_lo: int, keep_selected: bool, elapsed_sec: f64) -> bool {
	active_id := ""
	if ed.active_block_idx >= 0 && ed.active_block_idx < len(ed.doc.blocks) {
		note_commit_active_field(ed)
		active_id = strings.clone(ed.doc.blocks[ed.active_block_idx].id, context.temp_allocator)
	}
	if !note_apply_entry(ed, note_group_move(&ed.doc, lo, hi, new_lo), elapsed_sec) do return false
	if len(active_id) > 0 do ed.active_block_idx = note_find_block(&ed.doc, active_id)
	if keep_selected {
		dst := clamp(new_lo, 0, len(ed.doc.blocks) - (hi - lo + 1))
		note_bsel_set(ed, dst, dst + hi - lo)
	}
	return true
}

// Replaces blocks lo..=hi (or inserts at lo when hi < lo) with clones of `src`, returning one undo step.
// src[keep] is one of the replaced blocks, changed: it stays itself, with its id and its chat.
note_group_replace :: proc(doc: ^Note_Doc, lo, hi: int, src: []Note_Block, keep := -1) -> (e: Note_Undo_Entry, first_idx, last_idx: int) {
	if doc == nil || len(src) == 0 do return {}, -1, -1
	ins_at := clamp(lo, 0, len(doc.blocks))
	if hi >= lo && lo >= 0 && hi < len(doc.blocks) {
		for i in lo ..= hi do append(&e.before, note_block_at(doc, i))
		for i := hi; i >= lo; i -= 1 {
			note_block_destroy(&doc.blocks[i])
			ordered_remove(&doc.blocks, i)
		}
	}
	for &b, k in src {
		cp := note_block_clone(&b)
		if k != keep {
			delete(cp.id)
			cp.id = note_next_block_id(doc)
			cp.chat = {}
		}
		inject_at(&doc.blocks, ins_at + k, cp)
		append(&e.after, note_block_at(doc, ins_at + k))
	}
	doc.updated_at = diri_now_unix()
	return e, ins_at, ins_at + len(src) - 1
}

note_clipboard_text :: proc(allocator := context.temp_allocator) -> string {
	n := int(diri_os_clipboard_text_len())
	if n > PASTE_MAX {
		app_notice(.Paste_Too_Long)
		return ""
	}
	return clip_text(allocator)
}

@(private = "file")
note_parse_paste_blocks :: proc(clip: string, plain: bool) -> (tmp: Note_Doc) {
	if len(clip) == 0 do return
	if plain {
		lines := strings.split_lines(clip, context.temp_allocator)
		for ln in lines {
			_ = note_insert_block(&tmp, len(tmp.blocks), .Paragraph, ln)
		}
		if len(tmp.blocks) == 0 {
			_ = note_insert_block(&tmp, 0, .Paragraph, clip)
		}
		return
	}
	note_doc_from_markdown(&tmp, clip)
	// Nothing but lines of text: each stays a line. Markdown would run them together.
	only_text := strings.contains(clip, "\n")
	for b in tmp.blocks do only_text &&= b.kind == .Paragraph
	if only_text {
		note_doc_destroy(&tmp)
		tmp = {}
		for ln in strings.split_lines(clip, context.temp_allocator) {
			if s := strings.trim_space(ln); len(s) > 0 do _ = note_insert_block(&tmp, len(tmp.blocks), .Paragraph, s)
		}
	}
	if len(tmp.blocks) == 0 {
		_ = note_insert_block(&tmp, 0, .Paragraph, clip)
	}
	return
}

@(private = "file")
note_focus_after_paste :: proc(ed: ^Note_Editor_State, idx: int, cursor_pos: int = -1) {
	if idx < 0 || idx >= len(ed.doc.blocks) do return
	if ed.doc.blocks[idx].kind == .Divider {
		note_bsel_set(ed, idx, idx)
	} else {
		note_focus_block(ed, idx, false, cursor_pos)
	}
}

note_bsel_copy :: proc(ed: ^Note_Editor_State) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	if !ok do return false
	md := note_blocks_markdown(&ed.doc, lo, hi)
	clip_set_markdown(md) // words_copy.odin
	return true
}

note_bsel_paste :: proc(ed: ^Note_Editor_State, clip: string, plain: bool, elapsed_sec: f64) -> bool {
	lo, hi, ok := note_bsel_range(ed)
	if !ok || len(clip) == 0 do return false
	tmp := note_parse_paste_blocks(clip, plain)
	defer note_doc_destroy(&tmp)
	if len(tmp.blocks) == 0 do return false
	note_commit_active_field(ed)
	ed.active_block_idx = -1
	note_bsel_clear(ed)
	e, _, last_idx := note_group_replace(&ed.doc, lo, hi, tmp.blocks[:])
	if !note_apply_entry(ed, e, elapsed_sec) do return false
	note_focus_after_paste(ed, last_idx, -1)
	return true
}

note_paste_unfocused :: proc(ed: ^Note_Editor_State, clip: string, plain: bool, elapsed_sec: f64) -> bool {
	if ed == nil || !ed.loaded || len(clip) == 0 do return false
	tmp := note_parse_paste_blocks(clip, plain)
	defer note_doc_destroy(&tmp)
	if len(tmp.blocks) == 0 do return false
	lo := len(ed.doc.blocks)
	hi := -1
	if len(ed.doc.blocks) == 1 && ed.doc.blocks[0].kind == .Paragraph && len(ed.doc.blocks[0].text) == 0 {
		lo, hi = 0, 0
	}
	e, _, last_idx := note_group_replace(&ed.doc, lo, hi, tmp.blocks[:])
	if !note_apply_entry(ed, e, elapsed_sec) do return false
	note_focus_after_paste(ed, last_idx, -1)
	return true
}

note_paste_multiline_into_block :: proc(ed: ^Note_Editor_State, clip: string, elapsed_sec: f64) -> bool {
	i := ed.active_block_idx
	if ed == nil || !ed.loaded || i < 0 || i >= len(ed.doc.blocks) || len(clip) == 0 do return false
	tmp := note_parse_paste_blocks(clip, false)
	defer note_doc_destroy(&tmp)
	if len(tmp.blocks) == 0 do return false

	note_commit_active_field(ed)
	f := &ed.active_field
	s := field_str(f)
	lo_sel, hi_sel, has_sel := field_sel_range(f)
	left := strings.clone(has_sel ? s[:lo_sel] : s[:field_cursor(f)], context.temp_allocator)
	right := strings.clone(has_sel ? s[hi_sel:] : s[field_cursor(f):], context.temp_allocator)

	// Single plain paragraph pasted mid-text stays inline in the current block.
	if len(tmp.blocks) == 1 && tmp.blocks[0].kind == .Paragraph && (len(left) > 0 || len(right) > 0) {
		if field_append_text(f, tmp.blocks[0].text, allow_newlines = false) {
			note_commit_active_field(ed)
			note_mark_dirty(ed, elapsed_sec)
			return true
		}
		return false
	}

	b := &ed.doc.blocks[i]
	repl := make([dynamic]Note_Block, 0, len(tmp.blocks) + 2)
	defer {
		for &rb in repl do note_block_destroy(&rb)
		delete(repl)
	}

	keep := -1 // which of them is still this block
	if len(left) > 0 {
		keep = 0
		if tmp.blocks[0].kind == .Paragraph {
			first := note_block_clone(b)
			delete(first.text)
			first.text = strings.concatenate({left, tmp.blocks[0].text})
			append(&repl, first)
			for k in 1 ..< len(tmp.blocks) do append(&repl, note_block_clone(&tmp.blocks[k]))
		} else {
			first := note_block_clone(b)
			delete(first.text)
			first.text = strings.clone(left)
			append(&repl, first)
			for k in 0 ..< len(tmp.blocks) do append(&repl, note_block_clone(&tmp.blocks[k]))
		}
	} else if b.kind != .Paragraph && len(tmp.blocks) == 1 && tmp.blocks[0].kind == .Paragraph {
		keep = 0
		only := note_block_clone(b)
		delete(only.text)
		only.text = strings.clone(tmp.blocks[0].text)
		append(&repl, only)
	} else {
		for k in 0 ..< len(tmp.blocks) do append(&repl, note_block_clone(&tmp.blocks[k]))
	}

	caret_pos := -1
	if len(right) > 0 && len(repl) > 0 {
		last := &repl[len(repl) - 1]
		can_merge := last.kind != .Divider && last.kind != .Code_Block && last.kind != .Table && last.kind != .Math_Equation
		if can_merge {
			caret_pos = len(last.text)
			joined := strings.concatenate({last.text, right})
			delete(last.text)
			last.text = joined
			if keep < 0 && last.kind == b.kind { // pasted above its words
				keep = len(repl) - 1
				note_replace_str(&last.id, b.id)
				last.chat = b.chat
			}
		} else {
			tail := Note_Block{
				id     = strings.clone(""),
				kind   = .Paragraph,
				text   = strings.clone(right),
				detail = strings.clone(""),
				lang   = strings.clone(""),
				icon   = strings.clone(""),
			}
			append(&repl, tail)
			caret_pos = 0
		}
	}

	ed.active_block_idx = -1
	e, _, last_idx := note_group_replace(&ed.doc, i, i, repl[:], keep)
	if !note_apply_entry(ed, e, elapsed_sec) do return false
	note_focus_after_paste(ed, last_idx, caret_pos)
	return true
}

// ── Undo / redo of structural edits ──────────────────────────────────────────

// ⌘Z goes to these entries first when no text is being edited (blocks selected, or nothing focused).
note_editor_undo_first :: proc(ed: ^Note_Editor_State) -> bool {
	if ed == nil || !ed.loaded do return false
	if ed.blk.sel_active do return true
	return !ed.editing_title && (ed.active_block_idx < 0 || ed.active_block_idx >= len(ed.doc.blocks))
}

note_editor_undo :: proc(ed: ^Note_Editor_State, redo: bool, elapsed_sec: f64) -> bool {
	if ed == nil || !ed.loaded do return false
	u := &ed.blk
	src := redo ? &u.redo : &u.undo
	if len(src) == 0 do return false
	note_commit_active_field(ed)
	ed.active_block_idx = -1
	ed.editing_detail = false
	e := pop(src)
	lo, hi: int
	ok: bool
	if redo {
		lo, hi, ok = note_undo_swap(&ed.doc, e.before[:], e.after[:])
		append(&u.undo, e)
	} else {
		lo, hi, ok = note_undo_swap(&ed.doc, e.after[:], e.before[:])
		append(&u.redo, e)
	}
	if len(ed.doc.blocks) == 0 do _ = note_insert_block(&ed.doc, 0, .Paragraph, "")
	if ok {
		note_bsel_set(ed, lo, hi)
	} else {
		note_bsel_clear(ed)
	}
	note_mark_dirty(ed, elapsed_sec)
	return true
}

// ── Keyboard ─────────────────────────────────────────────────────────────────

// Keys that act on selected blocks, plus the ways into a selection from text: Esc selects the
// block being edited; ⌘A / Ctrl+A selects the whole document from regular lines (or when nothing
// is focused), and expands on the second press from contained fields (title, code, table, equation).
note_bsel_handle_key :: proc(ed: ^Note_Editor_State, ev: Event, elapsed_sec: f64) -> bool {
	if ev.kind != .Key_Down && ev.kind != .Text do return ed.blk.sel_active && ev.kind == .IME_Marked
	has_cmd := (ev.mods & MOD_CMD) != 0
	has_shift := (ev.mods & MOD_SHIFT) != 0
	has_alt := (ev.mods & MOD_ALT) != 0
	n := len(ed.doc.blocks)

	if !ed.blk.sel_active {
		if ev.kind != .Key_Down || ed.slash.open do return false
		if has_cmd && !has_alt && !has_shift && ev.key == .A {
			if ed.editing_title {
				slo, shi, has_sel := field_sel_range(&ed.title_field)
				if n > 0 && (ed.title_field.len == 0 || (has_sel && slo == 0 && shi == ed.title_field.len)) {
					note_bsel_set(ed, 0, n - 1)
					return true
				}
				return false
			}
			if ed.active_block_idx < 0 || ed.active_block_idx >= n {
				if n > 0 {
					note_bsel_set(ed, 0, n - 1)
					return true
				}
				return false
			}
			b := &ed.doc.blocks[ed.active_block_idx]
			f := &ed.active_field
			slo, shi, has_sel := field_sel_range(f)
			contained := note_block_is_multiline_enter(b, ed.editing_detail) || n <= 1
			if !contained || f.len == 0 || (has_sel && slo == 0 && shi == f.len) {
				note_bsel_set(ed, 0, n - 1)
				return true
			}
			return false
		}
		if ed.editing_title || ed.active_block_idx < 0 || ed.active_block_idx >= n do return false
		if ev.key == .Escape && !has_cmd {
			note_bsel_set(ed, ed.active_block_idx, ed.active_block_idx)
			return true
		}
		return false
	}

	if ev.kind == .Text do return true // typing over a block selection does nothing
	lo, hi, _ := note_bsel_range(ed)
	#partial switch ev.key {
	case .Escape:
		note_bsel_clear(ed)
		return true
	case .Backspace, .Delete:
		if has_cmd || has_alt do return true
		_ = note_bsel_delete(ed, elapsed_sec)
		return true
	case .Tab:
		_ = note_bsel_indent(ed, has_shift ? -1 : 1, elapsed_sec)
		return true
	case .Enter:
		head := clamp(ed.blk.sel_head, 0, n - 1)
		note_bsel_clear(ed)
		note_focus_block(ed, head, false, -1)
		return true
	case .Up, .Down:
		if has_cmd && has_shift {
			// ⌘⇧↑ / ⌘⇧↓ moves the selected blocks, as it moves a single one.
			dst := ev.key == .Up ? lo - 1 : lo + 1
			if dst >= 0 && dst + (hi - lo) < n do _ = note_bsel_move_to(ed, lo, hi, dst, true, elapsed_sec)
			return true
		}
		step := ev.key == .Up ? -1 : 1
		if has_shift {
			ed.blk.sel_head = clamp(ed.blk.sel_head + step, 0, n - 1)
		} else {
			edge := ev.key == .Up ? lo : hi
			t := clamp(edge + step, 0, n - 1)
			ed.blk.sel_anchor, ed.blk.sel_head = t, t
		}
		return true
	}
	if has_cmd && !has_alt {
		#partial switch ev.key {
		case .A:
			if has_shift do return false
			note_bsel_set(ed, 0, n - 1)
			return true
		case .C:
			if has_shift do return false
			_ = note_bsel_copy(ed)
			return true
		case .X:
			if has_shift do return false
			if note_bsel_copy(ed) do _ = note_bsel_delete(ed, elapsed_sec)
			return true
		case .V:
			clip := note_clipboard_text(context.temp_allocator)
			if len(clip) > 0 do _ = note_bsel_paste(ed, clip, has_shift, elapsed_sec)
			return true
		case .D:
			if has_shift do return false
			_ = note_bsel_duplicate(ed, elapsed_sec)
			return true
		}
	}
	return false
}

// main.odin asks before its global ⌘D (split pane): with blocks selected, ⌘D duplicates them.
note_editor_claims_key :: proc(ed: ^Note_Editor_State, ev: Event) -> bool {
	if ed == nil || !ed.loaded || !ed.blk.sel_active do return false
	return ev.kind == .Key_Down && (ev.mods & MOD_CMD) != 0 && ev.key == .D
}

// ── Pointer ─────────────────────────────────────────────────────────────────

// Starts a press that turns into a selection rectangle once the pointer travels.
note_press_begin :: proc(ed: ^Note_Editor_State, kind: Note_Press_Kind, block: int, x, y: f32) {
	u := &ed.blk
	u.press = kind
	u.press_block = block
	u.press_x = x
	u.press_cy = y + scroll_shown(&ed.scroll)
	u.cur_x, u.cur_y = x, y
	u.marquee = false
}

note_marquee_rect :: proc(ed: ^Note_Editor_State) -> Rect {
	u := &ed.blk
	ay := u.press_cy - scroll_shown(&ed.scroll)
	x0, x1 := min(u.press_x, u.cur_x), max(u.press_x, u.cur_x)
	y0, y1 := min(ay, u.cur_y), max(ay, u.cur_y)
	return Rect{x0, y0, x1 - x0, y1 - y0}
}

note_marquee_update :: proc(ed: ^Note_Editor_State) {
	n := min(ed.block_rect_count, len(ed.doc.blocks), len(ed.geom))
	lo, hi, ok := note_marquee_range(ed.geom[:n], note_marquee_rect(ed), ed.content_x - 48.0, ed.content_x + ed.content_w + 48.0)
	if !ok {
		ed.blk.sel_active = false
		return
	}
	// Anchor at the block the drag started from, so the range grows away from it.
	ay := ed.blk.press_cy - scroll_shown(&ed.scroll)
	if ay <= ed.blk.cur_y {
		ed.blk.sel_anchor, ed.blk.sel_head = lo, hi
	} else {
		ed.blk.sel_anchor, ed.blk.sel_head = hi, lo
	}
	ed.blk.sel_active = true
}

// Pointer moved with the button held. Returns true when the press is (now) a selection drag.
note_press_move :: proc(ed: ^Note_Editor_State, x, y: f32) -> bool {
	u := &ed.blk
	if u.press == .None do return false
	u.cur_x, u.cur_y = x, y
	if !u.marquee {
		start := false
		switch u.press {
		case .None:
		case .Empty:
			ay := u.press_cy - scroll_shown(&ed.scroll)
			start = abs(x - u.press_x) > NOTE_PRESS_SLOP || abs(y - ay) > NOTE_PRESS_SLOP
		case .Block:
			// Text drags stay in their block; leaving it vertically selects blocks instead.
			if u.press_block >= 0 && u.press_block < len(ed.geom) {
				br := ed.geom[u.press_block].block
				start = y < br.y - 2.0 || y > br.y + br.h + 2.0
			}
		}
		if !start do return false
		u.marquee = true
		note_commit_active_field(ed)
		ed.active_block_idx = -1
		ed.editing_detail = false
		ed.editing_title = false
		ed.slash.open = false
	}
	note_marquee_update(ed)
	return true
}

// Pointer released. Returns the press kind if it never became a selection drag (a plain click).
note_press_end :: proc(ed: ^Note_Editor_State) -> (click: Note_Press_Kind) {
	u := &ed.blk
	if u.press != .None && !u.marquee do click = u.press
	u.press = .None
	u.marquee = false
	return
}
