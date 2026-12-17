package diri

// The Changes pane keeps its place by line: the first line in view, by file and line number, is where it
// was after lines are revealed, a file is closed, Unified becomes Split or a new diff arrives
// (scroll_anchor.odin). Row numbers change in all of those, and the rows of a replaced diff can't be read.

Diff_Anchor :: struct {
	using at:       Scroll_Anchor, // id: the file's path, hashed
	header:         bool, // the file's header row, not a line
	old_no, new_no: i32,
	held:           bool, // set by a click: kept even at the very top, until the rows are built again
}

@(private = "file")
da_row :: proc(v: ^Diff_View, a: ^Diff_Anchor, ri: int) -> bool {
	row := v.rows[ri]
	a.header = row.kind == .File
	a.old_no, a.new_no = dv_row_nos(v, row)
	return a.header || a.old_no > 0 || a.new_no > 0
}

@(private = "file")
da_set :: proc(v: ^Diff_View, from, to, dir: int) -> bool {
	a := &v.anchor
	for ri := from; ri != to; ri += dir {
		if !da_row(v, a, ri) do continue
		id := text_hash(diff_file_display_path(&v.res.patch.files[v.rows[ri].file])) | 1
		scroll_anchor_pick(&a.at, id, v.row_y[ri], v.scroll.offset)
		a.held = false
		if dir < 0 && a.sub > 0 do a.sub, a.screen_y = 0, v.row_y[ri] - v.scroll.offset // above the view: pinned there
		return true
	}
	a^ = {}
	return false
}

// After the rows are drawn: the first line in view, if the person has scrolled since the last one.
diff_anchor_frame :: proc(v: ^Diff_View) {
	if v.res == nil || len(v.rows) == 0 do return
	if v.anchor.id != 0 && v.anchor.offset == v.scroll.offset do return
	_ = da_set(v, diff_first_visible_row(v.row_y[:], v.scroll.offset), len(v.rows), 1)
}

// A bar of hidden lines was clicked. Lines revealed over the next hunk push up what is above it; any
// others push down what is below.
diff_anchor_hold_gap :: proc(v: ^Diff_View, gap: int, upwards: bool) {
	ok := upwards ? da_set(v, gap + 1, len(v.rows), 1) : da_set(v, gap - 1, -1, -1)
	v.anchor.held = ok
}

@(private = "file")
da_find :: proc(v: ^Diff_View) -> int {
	a := &v.anchor
	for &f, fi in v.res.patch.files {
		if text_hash(diff_file_display_path(&f)) | 1 != a.id do continue
		head := v.file_row[fi]
		if a.header do return head
		end := fi + 1 < len(v.file_row) ? v.file_row[fi + 1] : len(v.rows)
		next := head
		for ri in head + 1 ..< end {
			o, n := dv_row_nos(v, v.rows[ri])
			if a.new_no > 0 ? n == a.new_no : o == a.old_no do return ri
			if next == head && a.new_no > 0 && n > a.new_no do next = ri // that line is gone or hidden: the one after it
		}
		return next
	}
	return -1
}

// After the rows are built again.
diff_anchor_restore :: proc(v: ^Diff_View) {
	a := &v.anchor
	held := a.held
	a.held = false
	if a.id == 0 || v.body_r.h <= 0 do return
	if v.scroll.offset <= 0 && !held do return // at the top, new files show up at the top
	ri := da_find(v)
	if ri < 0 do return
	scrolled := scroll_anchor_moved(&a.at, v.scroll.offset)
	v.scroll.offset = scroll_anchor_place(&a.at, v.row_y[ri], v.scroll.content_h - v.body_r.h)
	if scrolled do a.id = 0 // the line it was: what shows now is picked as it is drawn
}
