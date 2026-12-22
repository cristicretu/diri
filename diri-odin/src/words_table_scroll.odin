package diri

import "core:hash"
import "core:testing"

// ── Sideways scroll for Markdown tables and code blocks ──────────────────────────────────────
// A table whose columns need more room than the reading column first reaches past it (into
// `wide`, the room its lane leaves, words_md.odin) and then scrolls sideways under the pointer. Each drawn table
// that overflows records a hit for the frame; a sideways wheel over it moves its offset.
// Offsets are kept per table (by its header row, so a streaming table keeps its place as
// rows arrive) in a small fixed table: a collision only resets one table to its left edge.

WORDS_TABLE_SLOTS :: 32

// Room a wide table may take, as x bounds; zero = only the text column.
Words_Wide :: struct {
	left, right: f32,
}

// Where a table `total_w` wide sits for a text column at `x`, `w` wide. It is centred on the
// column and shifts toward whichever side of the lane has room, but never left of the text when
// it opens the reply (the author logo sits left of that line). What still does not fit scrolls.
words_table_place :: proc(x, w, total_w: f32, wide: Words_Wide, opens_reply: bool) -> (tbl_x, vis_w: f32) {
	if total_w <= w || wide.right <= x + w do return x, w
	left := x
	if !opens_reply && wide.left > 0 do left = min(x, wide.left)
	vis_w = min(total_w, wide.right - left)
	return clamp(x + (w - vis_w) / 2, left, wide.right - vis_w), vis_w
}

Words_Table_Hit :: struct {
	r:    Rect,
	key:  u64,
	over: f32,
	selectable: bool, // its text can be selected: a selection in it moves with it
}

@(private = "file")
Words_Table_Slot :: struct {
	key: u64,
	x:   f32,
}

@(private = "file", thread_local)
g_tbl_slots: [WORDS_TABLE_SLOTS]Words_Table_Slot
@(private = "file", thread_local)
g_tbl_hits: [WORDS_TABLE_SLOTS]Words_Table_Hit
@(private = "file", thread_local)
g_tbl_hit_count: int

// The header row and column count name a table.
words_table_key :: proc(doc: ^Words_Doc, blk: ^Words_Block) -> u64 {
	cols := max(1, blk.table_cols)
	h := hash.fnv64a(transmute([]u8)string("tbl"), u64(cols) * 0x9E3779B97F4A7C15)
	for c in 0 ..< cols {
		ci := blk.cell_start + c
		if ci >= len(doc.table_cells) do break
		h = hash.fnv64a(transmute([]u8)doc.table_cells[ci], h ~ u64(c + 1))
	}
	return h | 1
}

words_table_scroll_get :: proc(key: u64) -> f32 {
	s := &g_tbl_slots[key % WORDS_TABLE_SLOTS]
	return s.key == key ? s.x : 0
}

words_table_scroll_set :: proc(key: u64, x: f32) {
	g_tbl_slots[key % WORDS_TABLE_SLOTS] = {key, x}
}

// Call once per frame before anything draws Markdown.
words_tables_frame_begin :: proc() {
	g_tbl_hit_count = 0
}

words_tables_hit_count :: proc() -> int {
	return g_tbl_hit_count
}

words_tables_truncate_hits :: proc(n: int) {
	if n >= 0 && n < g_tbl_hit_count do g_tbl_hit_count = n
}

words_table_record_hit :: proc(dl: ^Draw_List, r: Rect, key: u64, over: f32, selectable := false) {
	if g_tbl_hit_count >= len(g_tbl_hits) do return
	vis := r
	if dl != nil && dl.clip.w > 0 && dl.clip.h > 0 do vis = rect_intersect(r, dl.clip)
	if vis.w <= 0 || vis.h <= 0 do return
	g_tbl_hits[g_tbl_hit_count] = {vis, key, over, selectable}
	g_tbl_hit_count += 1
}

// A mostly-sideways wheel over an overflowing table scrolls it. Returns true when the
// event belongs to a table (even at an edge, so the chat doesn't jump sideways gestures).
words_tables_wheel :: proc(ev: Event, sel: ^Words_Selection = nil, scroll_off: f32 = 0) -> bool {
	if abs(ev.dx) <= abs(ev.dy) do return false
	for h in g_tbl_hits[:g_tbl_hit_count] {
		if !rect_contains(h.r, ev.x, ev.y) do continue
		was := clamp(words_table_scroll_get(h.key), 0, h.over)
		now := clamp(was - ev.dx, 0, h.over)
		words_table_scroll_set(h.key, now)
		if sel != nil && sel.active && h.selectable { // the same words stay selected
			in_rows :: proc(y, off: f32, r: Rect) -> bool {return y - off >= r.y && y - off <= r.y + r.h}
			if in_rows(sel.ay, scroll_off, h.r) do sel.ax -= now - was
			if in_rows(sel.fy, scroll_off, h.r) do sel.fx -= now - was
		}
		return true
	}
	return false
}

// Where the block sits in its own width, while the pointer is on it.
words_table_thumb :: proc(dl: ^Draw_List, r: Rect, scroll_x, over: f32, th: ^Theme) {
	tw := max(24.0, (r.w - 8.0) * r.w / (r.w + over))
	x := r.x + 4.0 + (scroll_x / over) * (r.w - 8.0 - tw)
	draw_rect(dl, Rect{x, r.y + r.h - 6.0, tw, 3.0}, th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}, 1.5)
}

@(private = "file")
WIDE_TABLE :: "| Linear | PR | What it does | Base | Cancel the ticket? |\n|---|---|---|---|---|\n| PRD-11038 Mobile chat input floats | #15034 | On mobile web the composer stays at the bottom when the keyboard opens and closes, and the scroll-to-bottom button no longer covers answer text. | main | No. It closes when the PR merges. Review carefully, because it changes the mobile viewport setting for every page. |\n| PRD-11011 iOS attachments look old | #15035 | Images and files sent from iOS show as the new attachment cards on web instead of inline. | alpha | No. It needs design sign-off first. |\n"

@(test)
test_words_wide_table_reaches_past_column_then_scrolls :: proc(t: ^testing.T) {
	th := theme_dark()
	sm := size_metrics(.Default)
	quads := make([]Quad, 20000)
	defer delete(quads)
	// Same height however much room the table gets: the height caches stay valid.
	h_col := words_layout_or_draw_whole(nil, WIDE_TABLE, false, 0, 0, 600, sm, &th, false, "", "", -1, -1, true)
	draw :: proc(quads: []Quad, sm: Size_Metrics, th: ^Theme, right: f32) -> (f32, Draw_List) {
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 3000, 2000}}
		words_tables_frame_begin()
		h := words_layout_or_draw_whole(&dl, WIDE_TABLE, false, 100, 0, 600, sm, th, false, "", "", -1, -1, true, nil, nil, true, nil, Words_Wide{0, right})
		return h, dl
	}
	// One test touches the shared hit list, so tests running in parallel can't race on it.
	{
		dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 3000, 2000}}
		words_tables_frame_begin()
		_ = words_layout_or_draw_whole(&dl, "| A | B |\n|---|---|\n| 1 | 2 |\n", false, 0, 0, 600, sm, &th, false, "", "", -1, -1, true, nil, nil, true, nil, Words_Wide{0, 2000})
		testing.expect_value(t, g_tbl_hit_count, 0) // a small table fills the column and stays in it
	}
	h_wide, _ := draw(quads, sm, &th, 2900)
	testing.expect(t, abs(h_wide - h_col) < 0.01, "height does not depend on the room")
	testing.expect_value(t, g_tbl_hit_count, 0) // all of it fits: no sideways scroll

	_, _ = draw(quads, sm, &th, 900)
	testing.expect_value(t, g_tbl_hit_count, 1)
	hit := g_tbl_hits[0]
	testing.expect(t, abs(hit.r.x - 100) < 0.01 && abs(hit.r.w - 800) < 0.01, "reaches to the right limit, keeping its left edge")
	testing.expect(t, hit.over > 1, "the rest scrolls")

	// Sideways wheel scrolls and clamps; vertical wheel is left to the chat.
	testing.expect(t, !words_tables_wheel(Event{kind = .Scroll, x = 300, y = 20, dy = -40}), "vertical wheel passes through")
	testing.expect(t, words_tables_wheel(Event{kind = .Scroll, x = 300, y = 20, dx = -50}), "sideways wheel scrolls")
	testing.expect_value(t, words_table_scroll_get(hit.key), f32(50))
	_ = words_tables_wheel(Event{kind = .Scroll, x = 300, y = 20, dx = -100000})
	testing.expect_value(t, words_table_scroll_get(hit.key), hit.over)
	_ = words_tables_wheel(Event{kind = .Scroll, x = 300, y = 20, dx = 100000})
	testing.expect_value(t, words_table_scroll_get(hit.key), f32(0))
	testing.expect(t, !words_tables_wheel(Event{kind = .Scroll, x = 950, y = 20, dx = -50}), "outside the table")

	// Without room to reach past the column it scrolls inside it.
	_, _ = draw(quads, sm, &th, 0)
	testing.expect_value(t, g_tbl_hit_count, 1)
	testing.expect(t, abs(g_tbl_hits[0].r.w - 600) < 0.01, "stays in the column")
	words_table_scroll_set(hit.key, 0)
}

@(test)
test_words_table_place :: proc(t: ^testing.T) {
	room := Words_Wide{left = 40, right = 1400}
	// Fits the column: fills it.
	x, w := words_table_place(500, 640, 600, room, false)
	testing.expect(t, x == 500 && w == 640, "fits")
	// Wider: centred on the column.
	x, w = words_table_place(500, 640, 800, room, false)
	testing.expect(t, x == 420 && w == 800, "centred")
	// Little room on the left: shifts right.
	x, w = words_table_place(100, 640, 1000, room, false)
	testing.expect(t, x == 40 && w == 1000, "shifts right")
	// Wider than the right side: moves left into the free side.
	x, w = words_table_place(500, 640, 1200, room, false)
	testing.expect(t, x == 200 && w == 1200, "moves left")
	// Wider than the lane: the whole lane, and the rest scrolls.
	x, w = words_table_place(500, 640, 3000, room, false)
	testing.expect(t, x == 40 && w == 1360, "fills the lane")
	// Opening the reply: never left of the text, clear of the logo.
	x, w = words_table_place(500, 640, 1200, room, true)
	testing.expect(t, x == 500 && w == 900, "stays clear of the logo")
	// No room given: scrolls in the column.
	x, w = words_table_place(500, 640, 1200, {}, false)
	testing.expect(t, x == 500 && w == 640, "column only")
}
