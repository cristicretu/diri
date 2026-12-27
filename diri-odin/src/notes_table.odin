package diri

import "core:math"
import "core:strings"

// ── Notes: table layout, drawing and hover controls ──────────────────────────
//
// A table block's text is pipe rows ("Rule | Value"), first row the header. Layout is cached per
// block and rebuilt only when the text, the column width or the dragged widths change:
//   - columns fit their content (one line, plus padding); when they do not all fit, short columns
//     keep their natural width and the long ones share the rest, so a label column never takes half
//   - each row is as tall as its tallest wrapped cell, measured with the same text layout that draws it
//   - widths the user drags are stored on the block; if columns cannot fit at their widths the table
//     scrolls sideways inside the text column
// Editing controls appear only under the pointer and never move the table: a thin + bar along the
// bottom edge (add row) and right edge (add column), a grip on the hovered row and column (drag to
// reorder), and a resize line on column borders.

NOTE_TBL_MAX_COLS :: 32
NOTE_TBL_PAD_X :: f32(10.0)
NOTE_TBL_PAD_Y :: f32(7.0)
NOTE_TBL_MIN_COL :: f32(64.0)
NOTE_TBL_MAX_COL :: f32(1600.0)
NOTE_TBL_CTRL :: f32(20.0) // hover zone below the grid where the add-row bar appears (never inflates layout)
NOTE_TBL_BAR :: f32(14.0)
NOTE_TBL_RADIUS :: f32(6.0)

Note_Table_Geom :: struct {
	key:            u64,
	rows, cols:     int,
	col_w:          [NOTE_TBL_MAX_COLS]f32,
	row_h:          [dynamic]f32,
	total_w:        f32,
	grid_h:         f32,
	scroll_x:       f32,
	// Screen placement from the last draw (hit testing).
	grid_x, grid_y: f32,
	vis:            Rect,
	row_handle:     Rect,
	row_handle_idx: int,
	col_handle:     Rect,
	col_handle_idx: int,
}

note_table_text_metrics :: proc(sm: Size_Metrics) -> (pt, lh: f32) {
	ts := note_typeset_from_sm(sm)
	return ts.body_pt, ts.body_lh
}

note_table_cell_pad_x :: proc(pt: f32) -> f32 {
	return math.round(pt * 0.75) // 10px default (13pt), 9px compact (12pt) — .typeset 0.75em
}

note_table_cell_pad_y :: proc(pt: f32) -> f32 {
	return math.round(pt * 0.5) // 7px default (13pt), 6px compact (12pt) — .typeset 0.5em
}

note_table_cell_pad_l :: proc(col: int, pad_x: f32 = NOTE_TBL_PAD_X) -> f32 {
	return col == 0 ? 0.0 : pad_x
}

note_table_cell_inner_w :: proc(col: int, col_w: f32, pad_x: f32 = NOTE_TBL_PAD_X) -> f32 {
	return max(12.0, col_w - note_table_cell_pad_l(col, pad_x) - pad_x)
}

note_table_cell_style :: proc(header: bool) -> Font_Style {
	return header ? .Semibold : .Tabular
}

// Cells of one pipe row, trimmed, without allocating. Returns the cell count (capped at len(out)).
note_table_cells :: proc(row: string, out: []string) -> int {
	n := 0
	rest := row
	for n < len(out) {
		bar := strings.index_byte(rest, '|')
		if bar < 0 {
			out[n] = strings.trim_space(rest)
			n += 1
			break
		}
		out[n] = strings.trim_space(rest[:bar])
		n += 1
		rest = rest[bar + 1:]
	}
	return n
}

// What a pipe row holds past its first `cols` cells.
@(private = "file")
note_table_past :: proc(row: string, cols: int) -> string {
	rest := row
	for _ in 0 ..< cols {
		bar := strings.index_byte(rest, '|')
		if bar < 0 do return ""
		rest = rest[bar + 1:]
	}
	return rest
}

note_table_col_count :: proc(text: string) -> int {
	s := text
	first, _ := strings.split_lines_iterator(&s)
	if len(strings.trim_space(first)) == 0 do return 2
	cells: [NOTE_TBL_MAX_COLS]string
	return clamp(note_table_cells(first, cells[:]), 1, NOTE_TBL_MAX_COLS)
}

// Column widths for content of `natural` width in `avail` points. Everything fits: natural widths,
// the widest column takes the spare room. Otherwise columns narrower than an even share keep their
// natural width and the rest split what is left in proportion to their content, never below min_w
// (in which case the sum exceeds `avail` and the table scrolls).
note_table_fit_widths :: proc(natural: []f32, avail, min_w: f32, out: []f32) {
	n := min(len(natural), len(out))
	if n == 0 do return
	sum: f32 = 0
	widest := 0
	for c in 0 ..< n {
		sum += natural[c]
		if natural[c] > natural[widest] do widest = c
	}
	if sum <= avail {
		for c in 0 ..< n do out[c] = natural[c]
		out[widest] += avail - sum
		return
	}
	fixed: [NOTE_TBL_MAX_COLS]bool
	remaining := avail
	free := n
	for free > 0 {
		share := remaining / f32(free)
		changed := false
		for c in 0 ..< n {
			if fixed[c] || natural[c] > share do continue
			out[c] = natural[c]
			fixed[c] = true
			remaining -= natural[c]
			free -= 1
			changed = true
		}
		if !changed do break
	}
	if free > 0 {
		sum_free: f32 = 0
		for c in 0 ..< n do if !fixed[c] do sum_free += natural[c]
		for c in 0 ..< n {
			if fixed[c] do continue
			out[c] = max(min_w, remaining * natural[c] / max(1.0, sum_free))
		}
	}
	// A column that kept its full width may still hold more than 40% while another wraps: trim it
	// (labels wrap before values do) and give the room to the columns that are wrapping.
	if n < 2 do return
	cap_w := max(min_w, avail * 0.4)
	excess: f32 = 0
	for c in 0 ..< n {
		if out[c] > cap_w && fixed[c] {
			excess += out[c] - cap_w
			out[c] = cap_w
			fixed[c] = false
		} else {
			fixed[c] = out[c] < natural[c] // wrapping: takes the excess
		}
	}
	if excess <= 0 do return
	want: f32 = 0
	for c in 0 ..< n do if fixed[c] do want += natural[c] - out[c]
	if want <= 0 {
		out[widest] += excess
		return
	}
	for c in 0 ..< n do if fixed[c] do out[c] += excess * (natural[c] - out[c]) / want
}

@(private = "file")
note_table_key :: proc(text: string, widths: [NOTE_TBL_MAX_COLS]u16, avail, pt: f32) -> u64 {
	h := u64(0xcbf29ce484222325)
	for i in 0 ..< len(text) do h = (h ~ u64(text[i])) * 0x100000001b3
	for w in widths do h = (h ~ u64(w)) * 0x100000001b3
	h = (h ~ u64(transmute(u32)avail)) * 0x100000001b3
	h = (h ~ u64(transmute(u32)pt)) * 0x100000001b3
	h = (h ~ u64(text_fonts_gen())) * 0x100000001b3
	return h | 1
}

// Height of one cell's text at `w` points wide: the same call that draws it, without a draw list.
note_table_cell_text_h :: proc(cell: string, w, pt, lh: f32, header: bool, th: ^Theme) -> f32 {
	if len(cell) == 0 do return lh
	st := note_table_cell_style(header)
	cap_pt := max(11.0, pt - 1.0)
	return max(lh, draw_note_rich_text(nil, cell, 0, 0, max(12.0, w), pt, lh, st, header ? th.text : note_muted_color(th), th, caption_pt = cap_pt))
}

// Rebuilds column widths and row heights when the text, stored widths or available width changed.
note_table_relayout :: proc(tg: ^Note_Table_Geom, text: string, widths: [NOTE_TBL_MAX_COLS]u16, avail, pt, lh: f32, th: ^Theme) {
	key := note_table_key(text, widths, avail, pt)
	if tg.key == key do return
	tg.key = key
	cols := note_table_col_count(text)
	tg.cols = cols

	pad_x := note_table_cell_pad_x(pt)
	pad_y := note_table_cell_pad_y(pt)
	cells: [NOTE_TBL_MAX_COLS]string
	natural: [NOTE_TBL_MAX_COLS]f32
	for c in 0 ..< cols do natural[c] = NOTE_TBL_MIN_COL
	rows := 0
	s := text
	for line in strings.split_lines_iterator(&s) {
		cn := note_table_cells(line, cells[:cols])
		for c in 0 ..< cn {
			st := note_table_cell_style(rows == 0)
			pad_w := note_table_cell_pad_l(c, pad_x) + pad_x
			natural[c] = max(natural[c], math.ceil(measure_text(cells[c], pt, st)) + pad_w + 2.0)
		}
		rows += 1
	}
	if rows == 0 do rows = 1
	tg.rows = rows

	user := true
	for c in 0 ..< cols do if widths[c] == 0 do user = false
	if user {
		for c in 0 ..< cols do tg.col_w[c] = clamp(f32(widths[c]), NOTE_TBL_MIN_COL, NOTE_TBL_MAX_COL)
	} else {
		note_table_fit_widths(natural[:cols], avail, NOTE_TBL_MIN_COL, tg.col_w[:cols])
	}
	tg.total_w = 0
	for c in 0 ..< cols {
		tg.col_w[c] = math.round(tg.col_w[c])
		tg.total_w += tg.col_w[c]
	}

	resize(&tg.row_h, rows)
	tg.grid_h = 0
	s = text
	ri := 0
	for line in strings.split_lines_iterator(&s) {
		if ri >= rows do break
		cn := note_table_cells(line, cells[:cols])
		h := lh
		for c in 0 ..< cn {
			h = max(h, note_table_cell_text_h(cells[c], note_table_cell_inner_w(c, tg.col_w[c], pad_x), pt, lh, ri == 0, th))
		}
		tg.row_h[ri] = math.ceil(h + pad_y * 2.0)
		tg.grid_h += tg.row_h[ri]
		ri += 1
	}
	for ri < rows {
		tg.row_h[ri] = lh + pad_y * 2.0
		tg.grid_h += tg.row_h[ri]
		ri += 1
	}
}

note_table_geom_destroy :: proc(tg: ^Note_Table_Geom) {
	delete(tg.row_h)
	tg^ = {}
}

// Column whose right border is under x (within 4 points), or -1.
note_table_resize_hit :: proc(tg: ^Note_Table_Geom, x, y: f32) -> int {
	if tg.cols <= 0 || tg.vis.w <= 0 || y < tg.grid_y || y > tg.grid_y + tg.grid_h do return -1
	bx := tg.grid_x
	for c in 0 ..< tg.cols {
		bx += tg.col_w[c]
		if bx < tg.vis.x - 1.0 || bx > tg.vis.x + tg.vis.w + 1.0 do continue
		if abs(x - bx) <= 4.0 do return c
	}
	return -1
}

note_table_row_at :: proc(tg: ^Note_Table_Geom, y: f32) -> int {
	if y < tg.grid_y do return -1
	ry := tg.grid_y
	for r in 0 ..< tg.rows {
		ry += tg.row_h[r]
		if y < ry do return r
	}
	return -1
}

note_table_col_at :: proc(tg: ^Note_Table_Geom, x: f32) -> int {
	if x < tg.grid_x do return -1
	cx := tg.grid_x
	for c in 0 ..< tg.cols {
		cx += tg.col_w[c]
		if x < cx do return c
	}
	return -1
}

// ── Text edits ───────────────────────────────────────────────────────────────

@(private = "file")
note_table_set_text :: proc(b: ^Note_Block, s: string) {
	cloned := strings.clone(s)
	delete(b.text)
	b.text = cloned
}

// Moves row `from` to index `to` (rows are lines). Returns the new text in `allocator`.
note_table_move_row_text :: proc(text: string, from, to: int, allocator := context.temp_allocator) -> string {
	lines := strings.split_lines(text, context.temp_allocator)
	if from < 0 || from >= len(lines) || to < 0 || to >= len(lines) || from == to do return strings.clone(text, allocator)
	ln := lines[from]
	if from < to {
		copy(lines[from:to], lines[from + 1:to + 1])
	} else {
		copy(lines[to + 1:from + 1], lines[to:from])
	}
	lines[to] = ln
	return strings.join(lines, "\n", allocator)
}

// Moves column `from` to index `to` in every row; short rows are padded with empty cells.
note_table_move_col_text :: proc(text: string, from, to: int, allocator := context.temp_allocator) -> string {
	cols := note_table_col_count(text)
	if from < 0 || from >= cols || to < 0 || to >= cols || from == to do return strings.clone(text, allocator)
	sb := strings.builder_make(allocator)
	cells: [NOTE_TBL_MAX_COLS]string
	s := text
	first := true
	for line in strings.split_lines_iterator(&s) {
		if !first do strings.write_byte(&sb, '\n')
		first = false
		cn := note_table_cells(line, cells[:cols])
		for c in cn ..< cols do cells[c] = ""
		mv := cells[from]
		if from < to {
			copy(cells[from:to], cells[from + 1:to + 1])
		} else {
			copy(cells[to + 1:from + 1], cells[to:from])
		}
		cells[to] = mv
		for c in 0 ..< cols {
			if c > 0 do strings.write_string(&sb, " | ")
			strings.write_string(&sb, cells[c])
		}
		if rest := note_table_past(line, cols); len(rest) > 0 { // more than the table shows: kept where it is
			strings.write_string(&sb, " |")
			strings.write_string(&sb, rest)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
note_table_move_widths :: proc(w: ^[NOTE_TBL_MAX_COLS]u16, from, to: int) {
	if w[0] == 0 do return
	mv := w[from]
	if from < to {
		copy(w[from:to], w[from + 1:to + 1])
	} else {
		copy(w[to + 1:from + 1], w[to:from])
	}
	w[to] = mv
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
draw_note_grip_h :: proc(dl: ^Draw_List, cx, cy: f32, col: Color) {
	d: f32 = 2.2
	for r in 0 ..< 2 {
		for c in 0 ..< 3 {
			x := math.round(cx - 4.5 + f32(c) * 4.5 - d * 0.5)
			y := math.round(cy - 2.25 + f32(r) * 4.5 - d * 0.5)
			draw_rect(dl, Rect{x, y, d, d}, col, d * 0.5)
		}
	}
}

@(private = "file")
draw_note_table_bar :: proc(dl: ^Draw_List, r: Rect, hov: bool, th: ^Theme) {
	draw_rect(dl, r, hov ? th.active_fill : th.hover_fill, 4.0)
	draw_ui_icon(dl, .Plus, r.x + r.w * 0.5, r.y + r.h * 0.5, 12.0, hov ? th.text : th.text_secondary)
}

@(private = "file")
draw_note_table_handle :: proc(dl: ^Draw_List, r: Rect, vertical, hov: bool, th: ^Theme) {
	draw_rect(dl, r, hov ? th.hover_fill : surface_color(th, 3), 4.0, th.border_strong, 1.0)
	col := hov ? th.text_secondary : th.text_muted
	if vertical {
		draw_note_grip(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, col)
	} else {
		draw_note_grip_h(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, col)
	}
}

// Measures (dl == nil) or draws the table block at (col_x, y). Returns the block height, which does
// not depend on hover: the add-row strip is always reserved.
draw_note_table :: proc(
	dl: ^Draw_List,
	ed: ^Note_Editor_State,
	idx: int,
	col_x, y, col_w: f32,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
	is_active_main: bool,
	out_ime_rect: ^[4]f32,
) -> f32 {
	b := &ed.doc.blocks[idx]
	if idx >= len(ed.geom) do resize(&ed.geom, len(ed.doc.blocks))
	g := &ed.geom[idx]
	tg := &g.tbl
	src := is_active_main ? field_str(&ed.active_field) : b.text
	pt, lh := note_table_text_metrics(sm)
	mono_pt, mono_lh, _ := note_block_typography(.Table, sm)
	note_table_relayout(tg, src, b.col_widths, col_w, pt, lh, th)

	grid_h := tg.grid_h
	edit_h: f32 = 0
	if is_active_main {
		edit_h = draw_note_editable_field(nil, &ed.active_field, col_x + 12.0, 0, max(40.0, col_w - 24.0), mono_pt, mono_lh, .Mono, th.text, "Column | Column", th, false, nil) + 22.0
	}
	// Layout height equals the table grid itself (plus source editor while active), so vertical
	// spacing below a table matches .typeset 1-to-1 in both default and compact tiers.
	total_h := grid_h + edit_h
	if dl == nil do return total_h

	over := max(0, tg.total_w - col_w)
	tg.scroll_x = clamp(tg.scroll_x, 0, over)
	gx := col_x - tg.scroll_x
	vis_w := min(tg.total_w, col_w)
	vis := Rect{col_x, y, vis_w, grid_h}
	tg.grid_x, tg.grid_y, tg.vis = gx, y, vis
	tg.row_handle, tg.col_handle = {}, {}
	tg.row_handle_idx, tg.col_handle_idx = -1, -1
	tr := Rect{gx, y, tg.total_w, grid_h}

	op := &ed.blk.tbl_op
	op_here := op.kind != .None && op.block == idx
	busy := blocked || ed.drag_active || ed.blk.marquee || (op.kind != .None && !op_here)

	// Fluid Functionalism .typeset table: horizontal bottom borders per row, Semibold foreground
	// headers, Tabular muted body cells, first column flush left (no outer box or vertical grid).
	ts := note_typeset_from_sm(sm)
	muted := note_muted_color(th)
	bdr_col := note_border_color(th)
	pad_x := note_table_cell_pad_x(pt)
	pad_y := note_table_cell_pad_y(pt)
	old := clip_push(dl, Rect{col_x, y, vis_w, grid_h})
	cells: [NOTE_TBL_MAX_COLS]string
	ry := y
	s := src
	ri := 0
	for line in strings.split_lines_iterator(&s) {
		if ri >= tg.rows do break
		rh := tg.row_h[ri]
		if ry + rh >= dl.clip.y && ry <= dl.clip.y + dl.clip.h {
			cn := note_table_cells(line, cells[:tg.cols])
			cx := gx
			st := note_table_cell_style(ri == 0)
			col := ri == 0 ? th.text : muted
			for c in 0 ..< tg.cols {
				cw := tg.col_w[c]
				if c < cn && len(cells[c]) > 0 && cx + cw >= col_x && cx <= col_x + vis_w {
					pad_l := note_table_cell_pad_l(c, pad_x)
					inner_w := note_table_cell_inner_w(c, cw, pad_x)
					_ = draw_note_rich_text(dl, cells[c], cx + pad_l, ry + pad_y, inner_w, pt, lh, st, col, th, caption_pt = ts.caption_pt)
				}
				cx += cw
			}
			draw_rect(dl, Rect{tr.x, ry + rh - 1.0, tr.w, 1.0}, bdr_col)
		}
		ry += rh
		ri += 1
	}
	for ri < tg.rows {
		rh := tg.row_h[ri]
		draw_rect(dl, Rect{tr.x, ry + rh - 1.0, tr.w, 1.0}, bdr_col)
		ry += rh
		ri += 1
	}

	// Gesture feedback inside the grid
	if op_here {
		switch op.kind {
		case .None:
		case .Resize:
			bx := gx
			for c in 0 ..= min(op.index, tg.cols - 1) do bx += tg.col_w[c]
			draw_rect(dl, Rect{bx - 1.0, y, 2.0, grid_h}, th.focus_ring)
		case .Move_Row:
			if op.index < tg.rows {
				sy := y
				for r in 0 ..< op.index do sy += tg.row_h[r]
				draw_rect(dl, Rect{tr.x, sy, tr.w, tg.row_h[op.index]}, th.hover_fill)
				if op.target != op.index {
					ly := y
					for r in 0 ..< op.target do ly += tg.row_h[r]
					if op.target > op.index do ly += tg.row_h[op.target]
					draw_rect(dl, Rect{col_x, ly - 1.0, vis_w, 2.0}, th.focus_ring)
				}
			}
		case .Move_Col:
			if op.index < tg.cols {
				sx := gx
				for c in 0 ..< op.index do sx += tg.col_w[c]
				draw_rect(dl, Rect{sx, y, tg.col_w[op.index], grid_h}, th.hover_fill)
				if op.target != op.index {
					lx := gx
					for c in 0 ..< op.target do lx += tg.col_w[c]
					if op.target > op.index do lx += tg.col_w[op.target]
					draw_rect(dl, Rect{lx - 1.0, y, 2.0, grid_h}, th.focus_ring)
				}
			}
		}
	}
	resize_c := -1
	if !busy && !op_here {
		resize_c = note_table_resize_hit(tg, mx, my)
		if resize_c >= 0 {
			bx := gx
			for c in 0 ..= resize_c do bx += tg.col_w[c]
			draw_rect(dl, Rect{bx - 1.0, y, 2.0, grid_h}, th.focus_ring)
		}
	}
	dl.clip = old

	// Sideways scroll position, only while the table is wider than the column and under the pointer.
	zone := Rect{col_x - 12.0, y - 10.0, vis_w + 12.0 + NOTE_TBL_BAR + 10.0, grid_h + NOTE_TBL_CTRL + 10.0}
	in_zone := !busy && rect_contains(zone, mx, my)
	if over > 0.5 && (in_zone || op_here) {
		frac := col_w / tg.total_w
		tw := max(24.0, (col_w - 8.0) * frac)
		tx := col_x + 4.0 + (tg.scroll_x / over) * (col_w - 8.0 - tw)
		sb_col := th.dark ? Color{1, 1, 1, 0.22} : Color{0, 0, 0, 0.18}
		draw_rect(dl, Rect{tx, y + grid_h - 5.0, tw, 3.0}, sb_col, 1.5)
	}

	// Hover controls, drawn over the reserved strip and the right margin: the table never moves.
	if in_zone && !op_here && resize_c < 0 {
		right := col_x + vis_w
		bottom := y + grid_h
		if my >= bottom - 18.0 && mx >= col_x && mx <= right {
			ar := Rect{col_x, bottom + 4.0, vis_w, NOTE_TBL_BAR}
			g.add_row = ar
			draw_note_table_bar(dl, ar, rect_contains(ar, mx, my), th)
		}
		if tg.cols < NOTE_TBL_MAX_COLS && mx >= right - 18.0 && my >= y && my <= bottom {
			ac := Rect{right + 4.0, y, NOTE_TBL_BAR, grid_h}
			g.add_col = ac
			draw_note_table_bar(dl, ac, rect_contains(ac, mx, my), th)
		}
		// Row grip on the left border (data rows; the header stays first), column grip on the top
		// border. Not while an edge bar is up: one control at a time near the edges.
		hover_r := note_table_row_at(tg, my)
		bars := g.add_row.w > 0 || g.add_col.w > 0
		if bars do hover_r = -1
		if hover_r >= 1 && mx >= col_x - 10.0 && mx <= right {
			ry0 := y
			for r in 0 ..< hover_r do ry0 += tg.row_h[r]
			hr := Rect{col_x - 7.0, ry0 + tg.row_h[hover_r] * 0.5 - 10.0, 14.0, 20.0}
			tg.row_handle, tg.row_handle_idx = hr, hover_r
			draw_note_table_handle(dl, hr, true, rect_contains(hr, mx, my), th)
		}
		hover_c := note_table_col_at(tg, mx)
		if !bars && hover_c >= 0 && my >= y - 9.0 && my <= bottom {
			cx0 := gx
			for c in 0 ..< hover_c do cx0 += tg.col_w[c]
			mid := cx0 + tg.col_w[hover_c] * 0.5
			if mid >= col_x + 10.0 && mid <= right - 10.0 {
				hc := Rect{mid - 10.0, y - 7.0, 20.0, 14.0}
				tg.col_handle, tg.col_handle_idx = hc, hover_c
				draw_note_table_handle(dl, hc, false, rect_contains(hc, mx, my), th)
			}
		}
	}

	// Pipe-row source while the table is being edited.
	if is_active_main {
		er := Rect{col_x, y + grid_h + 8.0, col_w, edit_h - 8.0}
		tint_bg := Color{th.text[0], th.text[1], th.text[2], 0.07}
		draw_rect(dl, er, tint_bg, 8.0, th.focus_ring, 1.0)
		_ = draw_note_editable_field(dl, &ed.active_field, er.x + 12.0, er.y + 7.0, max(40.0, er.w - 24.0), mono_pt, mono_lh, .Mono, th.text, "Column | Column", th, true, out_ime_rect)
	}
	return total_h
}

// Pointer shape over a table's controls; ok = false when the pointer is not on one.
note_table_cursor :: proc(ed: ^Note_Editor_State, i: int, mx, my: f32) -> (Cursor_Kind, bool) {
	op := &ed.blk.tbl_op
	if op.kind == .Resize do return .EW_Resize, true
	if op.kind != .None do return .Pointer, true
	g := &ed.geom[i]
	if ed.doc.blocks[i].kind != .Table do return .Arrow, false
	if note_table_resize_hit(&g.tbl, mx, my) >= 0 do return .EW_Resize, true
	if rect_contains(g.add_row, mx, my) || rect_contains(g.add_col, mx, my) do return .Pointer, true
	if rect_contains(g.tbl.row_handle, mx, my) || rect_contains(g.tbl.col_handle, mx, my) do return .Pointer, true
	return .Arrow, false
}

// ── Pointer gestures ─────────────────────────────────────────────────────────

@(private = "file")
note_table_refresh_field :: proc(ed: ^Note_Editor_State, i: int) {
	if ed.active_block_idx == i && !ed.editing_detail {
		note_set_field_text(&ed.active_field, ed.doc.blocks[i].text, true)
	}
}

note_table_mouse_down :: proc(ed: ^Note_Editor_State, i: int, ev: Event, elapsed_sec: f64) -> bool {
	if i < 0 || i >= len(ed.doc.blocks) || i >= len(ed.geom) || ed.doc.blocks[i].kind != .Table do return false
	g := &ed.geom[i]
	b := &ed.doc.blocks[i]
	tg := &g.tbl
	add_row := g.add_row.w > 0 && rect_contains(g.add_row, ev.x, ev.y)
	add_col := g.add_col.w > 0 && rect_contains(g.add_col, ev.x, ev.y)
	if add_row || add_col {
		if ed.active_block_idx == i do note_commit_active_field(ed)
		before := note_block_clone(b)
		if add_row {
			note_table_add_row(b)
		} else {
			note_table_add_col(b)
		}
		note_undo_push(&ed.blk, note_block_edit_entry(&ed.doc, i, before))
		note_table_refresh_field(ed, i)
		note_mark_dirty(ed, elapsed_sec)
		return true
	}
	op := &ed.blk.tbl_op
	if c := note_table_resize_hit(tg, ev.x, ev.y); c >= 0 {
		if ed.active_block_idx == i do note_commit_active_field(ed)
		op^ = Note_Table_Op{kind = .Resize, block = i, index = c, start_x = ev.x, before = note_block_clone(b)}
		if b.col_widths[0] == 0 || b.col_widths[tg.cols - 1] == 0 {
			for k in 0 ..< tg.cols do b.col_widths[k] = u16(tg.col_w[k])
		}
		op.start_w = f32(b.col_widths[c])
		return true
	}
	if tg.row_handle_idx >= 1 && rect_contains(tg.row_handle, ev.x, ev.y) {
		if ed.active_block_idx == i do note_commit_active_field(ed)
		op^ = Note_Table_Op{kind = .Move_Row, block = i, index = tg.row_handle_idx, target = tg.row_handle_idx, before = note_block_clone(b)}
		return true
	}
	if tg.col_handle_idx >= 0 && rect_contains(tg.col_handle, ev.x, ev.y) {
		if ed.active_block_idx == i do note_commit_active_field(ed)
		op^ = Note_Table_Op{kind = .Move_Col, block = i, index = tg.col_handle_idx, target = tg.col_handle_idx, before = note_block_clone(b)}
		return true
	}
	return false
}

note_table_mouse_move :: proc(ed: ^Note_Editor_State, x, y: f32) -> bool {
	op := &ed.blk.tbl_op
	if op.kind == .None do return false
	if op.block < 0 || op.block >= len(ed.doc.blocks) || op.block >= len(ed.geom) do return true
	b := &ed.doc.blocks[op.block]
	tg := &ed.geom[op.block].tbl
	switch op.kind {
	case .None:
	case .Resize:
		w := clamp(op.start_w + (x - op.start_x), NOTE_TBL_MIN_COL, NOTE_TBL_MAX_COL)
		b.col_widths[op.index] = u16(math.round(w))
	case .Move_Row:
		r := note_table_row_at(tg, y)
		if r < 0 do r = y < tg.grid_y ? 1 : tg.rows - 1
		op.target = clamp(r, 1, max(1, tg.rows - 1))
	case .Move_Col:
		c := note_table_col_at(tg, x)
		if c < 0 do c = x < tg.grid_x ? 0 : tg.cols - 1
		op.target = clamp(c, 0, max(0, tg.cols - 1))
	}
	return true
}

note_table_mouse_up :: proc(ed: ^Note_Editor_State, elapsed_sec: f64) -> bool {
	op := &ed.blk.tbl_op
	if op.kind == .None do return false
	defer op^ = {}
	i := op.block
	if i < 0 || i >= len(ed.doc.blocks) || ed.doc.blocks[i].id != op.before.id {
		note_block_destroy(&op.before)
		return true
	}
	b := &ed.doc.blocks[i]
	changed := false
	switch op.kind {
	case .None:
	case .Resize:
		changed = b.col_widths != op.before.col_widths
		if math.abs(f32(b.col_widths[op.index]) - op.start_w) < 1.0 {
			b.col_widths = op.before.col_widths // a click on the border, not a drag
			changed = false
		}
	case .Move_Row:
		if op.target != op.index {
			note_table_set_text(b, note_table_move_row_text(b.text, op.index, op.target))
			changed = true
		}
	case .Move_Col:
		if op.target != op.index {
			note_table_set_text(b, note_table_move_col_text(b.text, op.index, op.target))
			note_table_move_widths(&b.col_widths, op.index, op.target)
			changed = true
		}
	}
	if changed {
		note_undo_push(&ed.blk, note_block_edit_entry(&ed.doc, i, op.before))
		note_table_refresh_field(ed, i)
		note_mark_dirty(ed, elapsed_sec)
	} else {
		note_block_destroy(&op.before)
	}
	return true
}

// Sideways wheel over a table that is wider than the column.
note_table_scroll :: proc(ed: ^Note_Editor_State, ev: Event) -> bool {
	if abs(ev.dx) <= abs(ev.dy) do return false
	n := min(ed.block_rect_count, len(ed.doc.blocks), len(ed.geom))
	for i in 0 ..< n {
		if ed.doc.blocks[i].kind != .Table do continue
		tg := &ed.geom[i].tbl
		over := tg.total_w - tg.vis.w
		if over <= 0.5 || !rect_contains(tg.vis, ev.x, ev.y) do continue
		tg.scroll_x = clamp(tg.scroll_x - ev.dx, 0, over)
		return true
	}
	return false
}
