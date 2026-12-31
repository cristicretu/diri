package diri

import "core:strings"

// ── Notes: two writers, one file ────────────────────────────────────────────
//
// An open note saves itself a moment after each edit, and an agent or the phone can write the same
// file in between. `ed.base` is the note as it was last read or written here, so a save can tell
// which side changed what:
//
//   only they changed a block   theirs
//   only you changed it         yours
//   both changed its text       yours, with theirs kept as a block right below
//   one side deleted it         gone, unless the other side changed it meanwhile
//   new blocks                  both sides' stay

// Call after ed.doc was read from or written to its file.
note_base_set :: proc(ed: ^Note_Editor_State) {
	note_doc_destroy(&ed.base)
	ed.base.id = strings.clone(ed.doc.id)
	ed.base.title = strings.clone(ed.doc.title)
	ed.base.icon = strings.clone(ed.doc.icon)
	ed.base.project_path = strings.clone(ed.doc.project_path)
	ed.base.parent = strings.clone(ed.doc.parent)
	ed.base.version = ed.doc.version
	ed.base.blocks = make([dynamic]Note_Block, 0, len(ed.doc.blocks))
	for &b in ed.doc.blocks do append(&ed.base.blocks, note_block_clone(&b))
	ed.disk_stamp = note_doc_stamp(ed.doc.id)
}

// Brings in what someone else wrote to the file since it was last read. False when nobody did.
note_take_disk :: proc(ed: ^Note_Editor_State) -> bool {
	stamp := note_doc_stamp(ed.doc.id)
	if stamp == 0 || stamp == ed.disk_stamp do return false
	theirs: Note_Doc
	if !note_doc_load(ed.doc.id, &theirs, disk = true) {
		note_doc_destroy(&theirs)
		return false
	}

	note_commit_active_field(ed)
	id_at :: proc(doc: ^Note_Doc, i: int) -> string {
		return i >= 0 && i < len(doc.blocks) ? strings.clone(doc.blocks[i].id, context.temp_allocator) : ""
	}
	u := &ed.blk
	active, anchor, head := id_at(&ed.doc, ed.active_block_idx), id_at(&ed.doc, u.sel_anchor), id_at(&ed.doc, u.sel_head)
	was_title := strings.clone(ed.doc.title, context.temp_allocator)
	was_asked := note_ask_words(ed)

	renamed := make(map[string]string, context.temp_allocator)
	note_doc_merge(&ed.doc, &ed.base, &theirs, &renamed)
	for &old in ed.base.blocks {
		if old.chat.n == 0 do continue
		if i := note_find_block(&ed.doc, old.id); i < 0 || ed.doc.blocks[i].chat != old.chat {
			note_chat_notice(.Lost)
			break
		}
	}
	ed.doc.disk_hash = theirs.disk_hash
	note_doc_destroy(&ed.base) // from here on, only what they didn't write counts as ours
	ed.base = theirs
	ed.disk_stamp = stamp
	if note_ask_words(ed) != was_asked do ed.theirs_sec = max(g_app.elapsed_sec, 0.001)

	now_id :: proc(renamed: map[string]string, id: string) -> string {
		return renamed[id] or_else id
	}
	for s in ([2]^[dynamic]Note_Undo_Entry{&u.undo, &u.redo}) do for &e in s do for list in ([2][]Note_Block_At{e.before[:], e.after[:]}) do for &a in list {
		if to, ok := renamed[a.blk.id]; ok {
			delete(a.blk.id)
			a.blk.id = strings.clone(to)
		}
		// Undo can restore text and position, but must never undo a later handoff.
		if a.blk.kind != .Todo_Item {
			a.blk.chat = {}
		} else if i := note_find_block(&ed.doc, a.blk.id); i >= 0 {
			a.blk.chat = ed.doc.blocks[i].chat
		} else if a.blk.chat.n > 0 { // deleted: it comes back with its chat, unless that is another's now
			for &b in ed.doc.blocks do if b.chat == a.blk.chat do a.blk.chat = {}
		}
		if to, ok := renamed[a.prev_id]; ok {
			delete(a.prev_id)
			a.prev_id = strings.clone(to)
		}
	}

	if ed.doc.title != was_title do note_set_field_text(&ed.title_field, note_title_field_text(ed.doc.title), true)
	if u.sel_active {
		u.sel_anchor = note_find_block(&ed.doc, now_id(renamed, anchor))
		u.sel_head = note_find_block(&ed.doc, now_id(renamed, head))
		u.sel_active = u.sel_anchor >= 0 && u.sel_head >= 0
	}
	if len(active) == 0 do return true
	if i := note_find_block(&ed.doc, now_id(renamed, active)); i >= 0 {
		b := &ed.doc.blocks[i]
		ed.active_block_idx = i
		ed.slash.block_idx = i
		ed.editing_detail = ed.editing_detail && b.kind == .Toggle
		if text := ed.editing_detail ? b.detail : b.text; text != field_str(&ed.active_field) {
			at := ed.active_field.cursor
			note_set_field_text(&ed.active_field, text, true)
			ed.active_field.cursor = min(at, ed.active_field.len)
			ed.slash.open = false
		}
	} else { // they deleted the block the cursor was in
		near := clamp(ed.active_block_idx, 0, len(ed.doc.blocks) - 1)
		ed.active_block_idx = -1
		note_focus_block(ed, near)
	}
	return true
}

// Merges `theirs` into `mine`; both started from `base`. `renamed` gets the blocks of mine whose id
// theirs had taken for another new block.
note_doc_merge :: proc(mine, base, theirs: ^Note_Doc, renamed: ^map[string]string) {
	Item :: struct {
		blk:          Note_Block,
		mine, theirs: int, // where it came from; -1 = not on that side
	}
	out := make([dynamic]Item, 0, len(mine.blocks) + len(theirs.blocks), context.temp_allocator)

	// Follow their order, unless the blocks were moved here.
	moved, last := false, -1
	for &b in mine.blocks do if i := note_find_block(base, b.id); i >= 0 {
		if i < last do moved = true
		last = i
	}
	lead, other := theirs, mine
	if moved do lead, other = mine, theirs
	item :: proc(b: ^Note_Block, lead_is_mine: bool, lead, other: int) -> Item {
		return lead_is_mine ? Item{note_block_clone(b), lead, other} : Item{note_block_clone(b), other, lead}
	}

	for &a, ai in lead.blocks {
		bi := note_find_block(base, a.id)
		oi := bi >= 0 ? note_find_block(other, a.id) : -1
		if bi >= 0 && oi >= 0 {
			m, th := moved ? ai : oi, moved ? oi : ai
			blk, clash := note_block_merge(&mine.blocks[m], &base.blocks[bi], &theirs.blocks[th])
			append(&out, Item{blk, m, th})
			if clash do append(&out, Item{note_block_clone(&theirs.blocks[th]), -1, -1})
		} else if bi < 0 || !note_block_same(&a, &base.blocks[bi]) {
			append(&out, item(&a, moved, ai, -1))
		}
	}
	at := -1 // where the previous block of `other` ended up
	for &b, oi in other.blocks {
		bi := note_find_block(base, b.id)
		if bi >= 0 && note_find_block(lead, b.id) >= 0 {
			for &it, k in out do if (moved ? it.theirs : it.mine) == oi do at = k
			for at + 1 < len(out) && out[at + 1].mine < 0 && out[at + 1].theirs < 0 do at += 1
			continue
		}
		if bi >= 0 && note_block_same(&b, &base.blocks[bi]) do continue
		at += 1
		inject_at(&out, at, item(&b, !moved, oi, -1))
	}

	pick :: proc(mine: ^string, base, theirs: string) {
		if mine^ != base || theirs == base do return
		delete(mine^)
		mine^ = strings.clone(theirs)
	}
	pick(&mine.title, base.title, theirs.title)
	pick(&mine.icon, base.icon, theirs.icon)
	pick(&mine.project_path, base.project_path, theirs.project_path)
	pick(&mine.parent, base.parent, theirs.parent)
	mine.version = max(mine.version, theirs.version)
	mine.next_block_seq = max(mine.next_block_seq, theirs.next_block_seq)

	for &b in mine.blocks do note_block_destroy(&b)
	clear(&mine.blocks)
	old := make([]string, len(out), context.temp_allocator)
	for &it, k in out {
		copied := it.mine < 0 && it.theirs < 0
		taken := it.theirs < 0 && note_find_block(base, it.blk.id) < 0 && note_find_block(theirs, it.blk.id) >= 0
		// A conflict copy, a renumbered insertion or a block kept only because
		// its text changed during deletion has no unambiguous owner.
		if copied || taken || ((it.mine < 0 || it.theirs < 0) && note_find_block(base, it.blk.id) >= 0) {
			it.blk.chat = {}
		}
		if copied || taken {
			if taken do old[k] = strings.clone(it.blk.id, context.temp_allocator)
			delete(it.blk.id)
			it.blk.id = ""
		}
		append(&mine.blocks, it.blk)
	}
	for &b, k in mine.blocks do if len(b.id) == 0 {
		b.id = note_next_block_id(mine)
		if len(old[k]) > 0 do renamed[old[k]] = strings.clone(b.id, context.temp_allocator)
	}
	if len(mine.blocks) == 0 do _ = note_insert_block(mine, 0, .Paragraph, "")
}

// Deletion wins over a link-only change.
@(private = "file")
note_block_same :: proc(a, b: ^Note_Block) -> bool {
	return(
		a.kind == b.kind && a.text == b.text && a.detail == b.detail && a.lang == b.lang && a.icon == b.icon &&
		a.checked == b.checked && a.collapsed == b.collapsed && a.indent == b.indent && a.col_widths == b.col_widths \
	)
}

// clash = both sides rewrote the same text, and mine came out untouched.
@(private = "file")
note_block_merge :: proc(m, b, t: ^Note_Block) -> (out: Note_Block, clash: bool) {
	differ :: proc(m, b, t: string) -> bool {return m != b && t != b && m != t}
	out = note_block_clone(m)
	if differ(m.text, b.text, t.text) || differ(m.detail, b.detail, t.detail) {
		out.chat = {}
		return out, true
	}
	str :: proc(m: ^string, b, t: string) {
		if m^ != b || t == b do return
		delete(m^)
		m^ = strings.clone(t)
	}
	str(&out.text, b.text, t.text)
	str(&out.detail, b.detail, t.detail)
	str(&out.lang, b.lang, t.lang)
	str(&out.icon, b.icon, t.icon)
	if m.kind == b.kind do out.kind = t.kind
	if m.chat == b.chat do out.chat = t.chat
	if out.kind != .Todo_Item || (m.chat != b.chat && t.chat != b.chat && m.chat != t.chat) {
		out.chat = {}
	}
	if m.checked == b.checked do out.checked = t.checked
	if m.collapsed == b.collapsed do out.collapsed = t.collapsed
	if m.indent == b.indent do out.indent = t.indent
	if m.col_widths == b.col_widths do out.col_widths = t.col_widths
	return
}
