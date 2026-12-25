package diri

// Copy sheen: what was just copied catches the light once, where it is. A thin diagonal line of light
// with a soft tail crosses it in COPY_SHEEN_SEC, over a code or LaTeX card (clipped to its corners), a
// terminal selection, or the text selected in a chat.
//
// The clipboard is set first; this only starts a clock. Each surface draws the light itself, right
// after its own text, so it scrolls, clips and is covered as that surface is.
//
// Shader: shader.metal / plat/quad.shader kind 32, one quad per card or selected row, and only for the
// rows the light is on. Cost: a redraw per display frame for COPY_SHEEN_SEC. After that nothing is
// drawn and nothing wakes. Reduce Motion: a still tint that fades over COPY_SHEEN_STILL_SEC.

COPY_SHEEN_KIND :: f32(32)
COPY_SHEEN_SEC :: f64(0.16)
COPY_SHEEN_STILL_SEC :: f64(0.12)
COPY_SHEEN_STILL_INK :: f32(0.06) // of the text colour, at its strongest
COPY_SHEEN_MAX :: 4 // at once; a fifth takes the oldest one's place
COPY_SHEEN_ROWS :: 160
COPY_SHEEN_AXIS :: [2]f32{0.9, 0.43589} // the way the light travels; the shaders hold the same

Copy_Sheen_On :: enum u8 {
	None,
	Card, // key and y_doc: the block's, as "Copied" finds it (words_code.odin)
	Text, // key: the chat
	Term, // key: the terminal
}

Copy_Sheen :: struct {
	on:    Copy_Sheen_On,
	key:   u64,
	y_doc: f32,
	t0:    f64, // app time
}

g_copy_sheens: [COPY_SHEEN_MAX]Copy_Sheen

// The rows of the chat selection copied last, in the chat's own space. Copy in the selection bar
// drops the selection, so they are kept here.
@(private = "file")
g_sheen_rows: struct {
	r:      [COPY_SHEEN_ROWS]Rect,
	n:      int,
	bounds: Rect,
}

// ── Timeline (pure; tested) ──────────────────────────────────────────────────

copy_sheen_sec :: proc(still: bool) -> f64 {
	return still ? COPY_SHEEN_STILL_SEC : COPY_SHEEN_SEC
}

// How far through it is, or not ok once it is over.
copy_sheen_progress :: proc(age: f64, still: bool) -> (p: f32, ok: bool) {
	if age < 0 || age >= copy_sheen_sec(still) do return 1, false
	return f32(age / copy_sheen_sec(still)), true
}

// Where the line is, along COPY_SHEEN_AXIS from the middle of `bounds`, and how long its tail is.
// It is on the first corner at 0 and its tail has left the last one at 1.
copy_sheen_head :: proc(bounds: Rect, p: f32) -> (head, tail: f32) {
	reach := copy_sheen_reach(bounds)
	tail = clamp(reach * 0.36, 14, 150)
	return -reach + (2 * reach + tail) * p * (1.3 - 0.3 * p), tail
}

@(private = "file")
copy_sheen_reach :: proc(r: Rect) -> f32 {
	return (r.w * COPY_SHEEN_AXIS.x + r.h * COPY_SHEEN_AXIS.y) * 0.5
}

// ── Starting ─────────────────────────────────────────────────────────────────

// Copied again, the same surface starts over.
copy_sheen_start :: proc(on: Copy_Sheen_On, key: u64, y_doc: f32 = 0) {
	slot := &g_copy_sheens[0]
	for &s in g_copy_sheens {
		if copy_sheen_is(&s, on, key, y_doc) {
			slot = &s
			break
		}
		if s.t0 < slot.t0 do slot = &s // an empty one is at 0
	}
	slot^ = {on, key, y_doc, g_app.elapsed_sec}
	if g_haptic_pointer && !g_marks_still do haptic(.Alignment) // haptics.odin
}

// ⌘C or Copy on text selected in the chat.
chat_copy_selection :: proc(app: ^App_State) -> bool {
	txt := chat_selected_text(app) // words_keep.odin
	if len(txt) == 0 do return false
	diri_os_clipboard_set(raw_data(txt), i32(len(txt)))
	live := app_active_store_thread(app)
	if live == nil do return true
	copy_sheen_take_rows(&app.words_wi, &app.words_sel)
	if g_sheen_rows.n > 0 do copy_sheen_start(.Text, text_hash(live.id))
	return true
}

@(private = "file")
copy_sheen_take_rows :: proc(wi: ^Words_Interact, sel: ^Words_Selection) {
	g := &g_sheen_rows
	g.n = 0
	view := wi.clip_vp
	view.y += wi.scroll_off
	cell: Words_Cell_Box
	for &run in wi.runs[:wi.run_count] {
		_, _, x0, x1, hit := words_run_sel_slice(&run, sel)
		x0, x1 = max(x0, run.vis_x0), min(x1, run.vis_x1)
		if !hit || x1 <= x0 do continue
		r := Rect{x0, run.y_doc, x1 - x0, run.r.h}
		if view.w > 0 && (r.y + r.h <= view.y || r.y >= view.y + view.h) do continue
		// The pieces of a line are one row, as its highlight is.
		if g.n > 0 && run.cell == cell {
			last := &g.r[g.n - 1]
			if abs((last.y + last.h * 0.5) - (r.y + r.h * 0.5)) < 7 {
				last^ = copy_sheen_union(last^, r)
				continue
			}
		}
		if g.n == len(g.r) do break
		g.r[g.n], cell = r, run.cell
		g.n += 1
	}
	if g.n > 0 do g.bounds = g.r[0]
	for r in g.r[:g.n] do g.bounds = copy_sheen_union(g.bounds, r)
}

@(private = "file")
copy_sheen_union :: proc(a, b: Rect) -> Rect {
	x, y := min(a.x, b.x), min(a.y, b.y)
	return {x, y, max(a.x + a.w, b.x + b.w) - x, max(a.y + a.h, b.y + b.h) - y}
}

// A program in the terminal set the clipboard (OSC 52): the selection lights only if that is the text it took.
copy_sheen_term_osc52 :: proc(ts: ^Term_Session, text: string) {
	if term_has_selection(ts) && term_extract_selected_text(ts) == text do copy_sheen_start(.Term, copy_sheen_term_key(ts))
}

copy_sheen_term_key :: proc(ts: ^Term_Session) -> u64 {
	return u64(uintptr(ts))
}

@(private = "file")
copy_sheen_is :: proc(s: ^Copy_Sheen, on: Copy_Sheen_On, key: u64, y_doc: f32) -> bool {
	return s.on == on && s.key == key && abs(s.y_doc - y_doc) <= 24
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
copy_sheen_find :: proc(on: Copy_Sheen_On, key: u64, y_doc: f32 = 0) -> (p: f32, ok: bool) {
	for &s in g_copy_sheens {
		if copy_sheen_is(&s, on, key, y_doc) do return copy_sheen_progress(g_app.elapsed_sec - s.t0, g_marks_still)
	}
	return
}

// The light on `r`, a piece of `bounds`: the pieces of one selection share one sweep.
copy_sheen_draw :: proc(dl: ^Draw_List, r: Rect, radius: f32, bounds: Rect, p: f32, th: ^Theme) {
	if r.w < 1 || r.h < 1 do return
	if g_marks_still {
		tint := th.text
		tint[3] = COPY_SHEEN_STILL_INK * (1 - p * p)
		draw_rect(dl, r, tint, radius)
		return
	}
	head, tail := copy_sheen_head(bounds, p)
	d := [2]f32{bounds.x + bounds.w * 0.5 - r.x - r.w * 0.5, bounds.y + bounds.h * 0.5 - r.y - r.h * 0.5}
	head += d.x * COPY_SHEEN_AXIS.x + d.y * COPY_SHEEN_AXIS.y
	reach := copy_sheen_reach(r)
	if head < -reach - tail * 0.5 || head > reach + tail * 1.3 do return // not on this piece
	dark: f32 = th.dark ? 1 : 0
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = min(radius, r.w * 0.5, r.h * 0.5), border_width = tail,
		kind = COPY_SHEEN_KIND,
		u0 = head, u1 = head, v0 = dark, v1 = dark,
	})
}

// A card in a chat, after its content. `copy_y` is the top of its Copy button, as for words_is_copied.
copy_sheen_card :: proc(dl: ^Draw_List, wi: ^Words_Interact, r: Rect, radius: f32, key: u64, copy_y: f32, th: ^Theme) {
	if wi == nil do return
	p, ok := copy_sheen_find(.Card, key, copy_y + wi.scroll_off)
	if !ok do return
	seen := r // a card taller than the view: the light crosses what shows of it
	if wi.clip_vp.w > 0 do seen = rect_intersect(r, wi.clip_vp)
	copy_sheen_draw(dl, r, radius, seen, p, th)
}

copy_sheen_text :: proc(dl: ^Draw_List, wi: ^Words_Interact, thread_id: string, th: ^Theme) {
	g := &g_sheen_rows
	if g.n == 0 do return
	p, ok := copy_sheen_find(.Text, text_hash(thread_id))
	if !ok {
		g.n = 0
		return
	}
	bounds := g.bounds
	bounds.y -= wi.scroll_off
	for r in g.r[:g.n] do copy_sheen_draw(dl, {r.x, r.y - wi.scroll_off, r.w, r.h}, 2, bounds, p, th)
}

// Over the terminal's rows, on the same cells as the selection's highlight.
copy_sheen_term :: proc(dl: ^Draw_List, ts: ^Term_Session, ox, oy, cell_w, cell_h: f32, cols, rows: int, th: ^Theme) {
	p, ok := copy_sheen_find(.Term, copy_sheen_term_key(ts))
	if !ok do return
	from, to, has := term_selection_normalized(ts.selection)
	if !has do return
	row_rect :: proc(ts: ^Term_Session, ox, oy, cell_w, cell_h: f32, cols, y: int, from, to: Term_Sel_Point) -> (r: Rect, ok: bool) {
		row := term_window_to_abs_row(ts, y)
		if row < from.row || row > to.row do return
		c0 := row == from.row ? clamp(from.col, 0, cols) : 0
		c1 := row == to.row ? clamp(to.col, 0, cols) : cols
		if c0 >= c1 do return
		b := term_cell_bounds(ox, oy, cell_w, cell_h, c0, y, c1 - c0)
		return {b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0}, true
	}
	bounds: Rect
	for y in 0 ..< rows {
		r := row_rect(ts, ox, oy, cell_w, cell_h, cols, y, from, to) or_continue
		bounds = bounds.w == 0 ? r : copy_sheen_union(bounds, r)
	}
	for y in 0 ..< rows {
		r := row_rect(ts, ox, oy, cell_w, cell_h, cols, y, from, to) or_continue
		copy_sheen_draw(dl, r, 0, bounds, p, th)
	}
}

// End of app_frame. True while a sheen is on: it wants every frame.
copy_sheen_frame_end :: proc(now: f64) -> (moving: bool) {
	for &s in g_copy_sheens {
		if s.on == .None do continue
		if _, ok := copy_sheen_progress(now - s.t0, g_marks_still); ok do moving = true
		else do s = {}
	}
	return
}
