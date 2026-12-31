package diri

// A note keeps its place by block: the first one in view stays where it is when the pane is resized, a
// toggle opens or closes, or an agent edits the note above it (scroll_anchor.odin).

// The block at content y = `y`, for the next frame. `y` and `h` as just drawn.
note_anchor_note :: proc(ed: ^Note_Editor_State, i: int, y, h: f32, vp: Rect, picked: ^bool) {
	if picked^ || y + h <= vp.y do return
	picked^ = true
	if ed.anchor.id != 0 && ed.anchor.offset == ed.scroll.offset do return
	off := ed.scroll.offset
	scroll_anchor_pick(&ed.anchor, text_hash(ed.doc.blocks[i].id) | 1, y - vp.y + scroll_shown(&ed.scroll), off)
}

// Before the note is drawn: the offset that leaves the anchored block where it was. `y` is where the
// first block would be with nothing scrolled. Blocks above it that changed are measured here, and then
// not again when they are drawn.
note_anchor_frame :: proc(ed: ^Note_Editor_State, y, col_x, col_w: f32, width_bits: u64, vp: Rect, th: ^Theme, sm: Size_Metrics, focused: bool) {
	a := &ed.anchor
	sa := &ed.scroll
	if a.id == 0 || ed.editing_title || sa.dragging || sa.offset <= 0 || sa.offset != a.offset do return
	ts := note_typeset_from_sm(sm)
	at := -1
	for &b, i in ed.doc.blocks do if text_hash(b.id) | 1 == a.id {
		at = i
		break
	}
	if at < 0 {
		a^ = {}
		return
	}
	y := y
	prev := Note_Block_Kind.Paragraph
	prev_indent := 0
	under := NOTE_UNDER_NONE
	for i in 0 ..= at {
		b := &ed.doc.blocks[i]
		y += note_block_gap_before(prev, i > 0, b.kind, ts, prev_indent, b.indent)
		prev, prev_indent = b.kind, b.indent
		if i == at do break
		g := &ed.geom[i]
		h := g.h
		live := focused && ed.active_block_idx == i
		if key := note_block_layout_key(b, width_bits); live || g.key != key {
			h = draw_or_measure_note_block(nil, ed, i, 1, col_x, 0, col_w, th, sm, -1, -1, true, focused, nil)
			if !live do g.h, g.key = h, key
		}
		y += b.kind == .Divider ? 1.0 : max(ts.body_lh, h)
		if u := note_under_step(ed, &under, i); u >= 0 do y += note_under_h(ed, u, ts)
	}
	// How far there is to scroll is only known once the note is drawn: what moved, moved the end too.
	sa.offset = scroll_anchor_place(a, y, max(0, sa.content_h - vp.h) + max(0, y + a.sub - a.screen_y - sa.offset))
}
