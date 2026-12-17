package diri

// Keyboard position in the Changes pane: ] and [ step through files, J and K through hunks.
//
// The position is a row, not just a scroll offset. Near the end of a diff the last files can't reach
// the top of the pane, and the next key (and S) still has to know which one was reached. Scrolling
// any other way lets go of it, and the file at the top is the current one again.

import "core:math"

DIFF_NAV_DUR :: f32(0.16)

Diff_Nav :: struct {
	on:       bool,
	mark:     bool, // reached with a key or the file list: the row gets a mark
	row:      int,
	at:       f32, // the scroll offset this position goes with
	moving:   bool,
	sp:       Spring,
	path:     [512]u8, // the row's file, and its place among the file's stops, to find it after a rebuild
	path_len: int,
	file:     int,
	nth:      int,
}

g_diff_nav_motion: bool // tests: glide like the app (they snap by default)

diff_nav_live :: proc(v: ^Diff_View) -> bool {
	return v.nav.on && v.nav.row < len(v.rows) && abs(v.scroll.offset - v.nav.at) < 0.5
}

// The file ] [ and S work from, and the one the file list highlights.
diff_nav_file :: proc(v: ^Diff_View) -> int {
	if len(v.rows) == 0 do return 0
	if diff_nav_live(v) do return int(v.rows[v.nav.row].file)
	return int(v.rows[diff_first_visible_row(v.row_y[:], v.scroll.offset)].file)
}

// Scroll offset that would put `row` at the top, under its file's sticky header (past the end of
// the scroll range for the last rows).
@(private = "file")
nav_top :: proc(v: ^Diff_View, row: int) -> f32 {
	return v.row_y[row] - (v.rows[row].kind == .File ? 0 : DIFF_ROW_FILE_H)
}

@(private = "file")
nav_rest :: proc(v: ^Diff_View, row: int) -> f32 {
	return clamp(nav_top(v, row), 0, max(0, v.scroll.content_h - v.body_r.h))
}

@(private = "file")
nav_set :: proc(v: ^Diff_View, row: int, mark: bool) {
	n := &v.nav
	n.on, n.mark, n.row = true, mark, row
	n.file = int(v.rows[row].file)
	ws_set(n.path[:], &n.path_len, diff_file_display_path(&v.res.patch.files[n.file]))
	n.nth = 0
	for s in v.stops do if s > v.file_row[n.file] && s <= row do n.nth += 1
}

diff_nav_to :: proc(v: ^Diff_View, row: int, smooth: bool) {
	if v.res == nil || row < 0 || row >= len(v.rows) do return
	nav_set(v, row, true)
	scroll_area_still(&v.scroll)
	n := &v.nav
	to := nav_rest(v, row)
	still := !smooth || v.body_r.h <= 0
	if !still {
		when ODIN_TEST { still = !g_diff_nav_motion } else { still = diri_os_reduce_motion() }
	}
	if still {
		n.moving = false
		v.scroll.offset = to
	} else {
		n.moving = true
		n.sp = Spring{value = v.scroll.offset, target = to}
	}
	n.at = v.scroll.offset
}

// A click in the body: its file is the current one, and the keys go on from there.
diff_nav_here :: proc(v: ^Diff_View, row: int) {
	nav_set(v, row, false)
	v.nav.moving = false
	v.nav.at = v.scroll.offset
}

// To the next (+1) or previous (-1) of `stops` (ascending rows). Stays put at either end.
diff_nav_go :: proc(v: ^Diff_View, dir: int, stops: []int) {
	if v.res == nil || len(v.rows) == 0 do return
	live := diff_nav_live(v)
	if dir > 0 {
		for s in stops {
			if live ? s > v.nav.row : nav_top(v, s) > v.scroll.offset + 1 {
				diff_nav_to(v, s, true)
				return
			}
		}
		return
	}
	#reverse for s in stops {
		if live ? s < v.nav.row : nav_top(v, s) < v.scroll.offset - 1 {
			diff_nav_to(v, s, true)
			return
		}
	}
}

// Once per frame, before the rows are drawn. True while gliding.
diff_nav_step :: proc(v: ^Diff_View, dt: f32) -> bool {
	n := &v.nav
	live := diff_nav_live(v)
	if !live do n.moving = false
	if n.moving {
		_ = spring_step(&n.sp, dt, DIFF_NAV_DUR)
		if math.abs(n.sp.target - n.sp.value) < 0.5 {
			n.sp.value = n.sp.target
			n.moving = false
		}
		v.scroll.offset = n.sp.value
	}
	scroll_area_clamp(&v.scroll, v.body_r.h)
	if live do n.at = v.scroll.offset
	return n.moving
}

// Where the current row was, or -1 when there is none to keep.
diff_nav_before_build :: proc(v: ^Diff_View) -> f32 {
	if !diff_nav_live(v) || v.nav.row >= len(v.row_y) do return -1
	return v.row_y[v.nav.row]
}

// Finds the current row again in the new table and keeps it where it was on screen. When its file is
// gone (staged while looking at Unstaged) the file that took its place comes to the top.
diff_nav_after_build :: proc(v: ^Diff_View, old_y: f32) {
	n := &v.nav
	if old_y < 0 || len(v.file_row) == 0 {
		n.on, n.moving = false, false
		return
	}
	fi := -1
	for &f, i in v.res.patch.files {
		if diff_file_display_path(&f) == string(n.path[:n.path_len]) {
			fi = i
			break
		}
	}
	if fi < 0 {
		if n.mark {
			diff_nav_to(v, v.file_row[min(n.file, len(v.file_row) - 1)], false)
		} else {
			n.on = false
		}
		return
	}
	row := v.file_row[fi]
	end := fi + 1 < len(v.file_row) ? v.file_row[fi + 1] : len(v.rows)
	left := n.nth
	for s in v.stops {
		if left == 0 do break
		if s > v.file_row[fi] && s < end {
			row = s
			left -= 1
		}
	}
	mark := n.mark
	nav_set(v, row, mark)
	if mark {
		v.scroll.offset += v.row_y[row] - old_y
		if n.moving {
			n.sp.value = v.scroll.offset
			n.sp.target = nav_rest(v, row)
		}
	}
	n.at = v.scroll.offset
}
