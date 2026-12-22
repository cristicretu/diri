package diri

// Find in diff (⌘F): case-insensitive search across every loaded diff file (including collapsed
// files), auto-unfolding a collapsed file when navigating to a match inside it, highlighting hits
// in Unified and Split layouts, and scrolling cleanly to the active match.

import "base:runtime"
import "core:fmt"
import "core:strings"

Diff_Find_Hit :: struct {
	file: i32, // index into patch.files
	line: i32, // index into patch.lines
	b0:   i32, // byte start in line.text
	b1:   i32, // byte end in line.text
}

Diff_Find :: struct {
	open:    bool,
	focused: bool,
	field:   Text_Field,
	q:       [256]u8,
	q_len:   int,
	res_ptr: ^Diff_Result,
	serial:  u64,
	hits:    [dynamic]Diff_Find_Hit,
	cur:     int, // -1 when none
	// Geometry of the last drawn bar
	bar_r:   Rect,
	field_r: Rect,
	prev_r:  Rect,
	next_r:  Rect,
	close_r: Rect,
	ime:     [4]f32,
}

g_df: Diff_Find

// Scans every textual diff line across all files (including collapsed files) for `query`.
// Results are ordered by file -> hunk -> line so binary search by `line` is valid.
diff_find_scan :: proc(p: ^Diff_Patch, query: string, out: ^[dynamic]Diff_Find_Hit) {
	clear(out)
	if p == nil || len(query) == 0 do return
	qr := make([dynamic]rune, 0, len(query), context.temp_allocator)
	find_fold_query(query, &qr)
	if len(qr) == 0 do return
	ranges := make([dynamic][2]int, 0, 8, context.temp_allocator)
	for fi in 0 ..< len(p.files) {
		f := &p.files[fi]
		if f.binary || f.too_large || f.hunk_count == 0 do continue
		for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
			h := &p.hunks[hi]
			for li in h.first_line ..< h.first_line + h.line_count {
				ln := &p.lines[li]
				if ln.kind == .No_Newline || len(ln.text) == 0 do continue
				clear(&ranges)
				find_ranges(ln.text, qr[:], &ranges)
				for r in ranges {
					append(out, Diff_Find_Hit{
						file = i32(fi),
						line = i32(li),
						b0   = i32(r[0]),
						b1   = i32(r[1]),
					})
				}
			}
		}
	}
}

// First hit index for `line`, or -1 when `line` has no hits.
diff_find_first_hit_on_line :: proc(df: ^Diff_Find, line: i32) -> int {
	if !df.open || df.q_len == 0 || len(df.hits) == 0 do return -1
	h := df.hits[:]
	lo, hi := 0, len(h)
	for lo < hi {
		mid := (lo + hi) / 2
		if h[mid].line < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(h) && h[lo].line == line do return lo
	return -1
}

diff_find_open :: proc(df: ^Diff_Find, v: ^Diff_View) {
	if g_dga.mode != .None do diff_git_cancel_input()
	if !df.open {
		df.open = true
		df.res_ptr = nil
		df.serial = 0
	}
	df.focused = true
	_, _ = edit_field_apply(&df.field, .Select_All, false, nil, 0)
	diff_find_refresh(df, v)
}

diff_find_close :: proc(df: ^Diff_Find) {
	df.open = false
	df.focused = false
	df.cur = -1
	df.bar_r, df.field_r, df.prev_r, df.next_r, df.close_r = {}, {}, {}, {}, {}
}

diff_find_invalidate :: proc(df: ^Diff_Find) {
	df.res_ptr = nil
	df.serial = 0
}

// Re-scans when the query or loaded diff changed. Reveals the picked match on query change.
diff_find_refresh :: proc(df: ^Diff_Find, v: ^Diff_View) {
	if !df.open do return
	q := field_str(&df.field)
	res := v.res
	ser := res != nil ? res.serial : 0
	q_same := string(df.q[:df.q_len]) == q
	if df.res_ptr == res && df.serial == ser && q_same do return

	df.res_ptr = res
	df.serial = ser
	df.q_len = copy(df.q[:], q)
	if df.hits == nil do df.hits = make([dynamic]Diff_Find_Hit, 0, 64, runtime.heap_allocator())
	if res == nil || len(res.err) > 0 {
		clear(&df.hits)
		df.cur = -1
		return
	}
	diff_find_scan(&res.patch, q, &df.hits)
	if len(df.hits) == 0 {
		df.cur = -1
		return
	}
	// Pick the first hit at or after the current top visible row, else the first hit.
	first_line: i32 = 0
	if len(v.rows) > 0 && len(v.row_y) > 0 {
		ri := diff_first_visible_row(v.row_y[:], v.scroll.offset)
		for k := ri; k < len(v.rows); k += 1 {
			r := v.rows[k]
			if r.kind == .Line {
				first_line = r.a
				break
			}
			if r.kind == .Split {
				if r.a >= 0 do first_line = r.a
				else if r.b >= 0 do first_line = r.b
				break
			}
		}
	}
	df.cur = 0
	for h, i in df.hits {
		if h.line >= first_line {
			df.cur = i
			break
		}
	}
	if !q_same do diff_find_reveal(df, v)
}

// Steps to the next (+1) or previous (-1) match with wrap-around, auto-unfolding collapsed files.
diff_find_go :: proc(df: ^Diff_Find, v: ^Diff_View, dir: int) {
	if !df.open do return
	diff_find_refresh(df, v)
	if len(df.hits) == 0 do return
	df.cur = find_step(df.cur, len(df.hits), dir)
	diff_find_reveal(df, v)
}

// Ensures the active match's file is unfolded and scrolls the diff view to the match row.
diff_find_reveal :: proc(df: ^Diff_Find, v: ^Diff_View) {
	if v.res == nil || df.cur < 0 || df.cur >= len(df.hits) do return
	hit := df.hits[df.cur]
	if int(hit.file) < 0 || int(hit.file) >= len(v.res.patch.files) do return
	path := diff_file_display_path(&v.res.patch.files[hit.file])
	if key := dv_key(v, path); v.collapsed[key] {
		delete_key(&v.collapsed, key)
		w := v.built_w > 0 ? v.built_w : max(f32(400), v.body_r.w)
		diff_view_build_rows(v, w)
	} else if v.dirty || len(v.rows) == 0 {
		w := v.built_w > 0 ? v.built_w : max(f32(400), v.body_r.w)
		diff_view_build_rows(v, w)
	}
	if int(hit.file) >= len(v.file_row) do return
	start := v.file_row[hit.file]
	end := int(hit.file) + 1 < len(v.file_row) ? v.file_row[hit.file + 1] : len(v.rows)
	target_ri := -1
	for ri in start ..< end {
		row := v.rows[ri]
		if row.kind == .Line && row.a == hit.line {
			target_ri = ri
			break
		}
		if row.kind == .Split && (row.a == hit.line || row.b == hit.line) {
			target_ri = ri
			break
		}
	}
	if target_ri < 0 || target_ri >= len(v.row_y) do return
	y := v.row_y[target_ri]
	vh := v.body_r.h
	if vh > 0 {
		// Leave room for the sticky file header (DIFF_ROW_FILE_H) and floating find bar.
		top_pad := DIFF_ROW_FILE_H + 12
		if y < v.scroll.offset + top_pad || y + DIFF_ROW_LINE_H > v.scroll.offset + vh - 16 {
			v.scroll.offset = max(0, y - max(top_pad, vh * 0.35))
			scroll_area_clamp(&v.scroll, vh)
		}
	} else {
		v.scroll.offset = max(0, y - DIFF_ROW_FILE_H)
	}
	// Bring horizontal match column into view when horizontally scrolled.
	if int(hit.line) < len(v.res.patch.lines) {
		mw := measure_text("0", DIFF_CODE_PT, .Mono)
		if mw > 0 && v.body_r.w > 0 {
			split := v.layout == .Split
			code_w := (split ? v.half_w : v.body_r.w) - v.gutter_w - 22
			if code_w > mw * 4 {
				col := dv_col_of(v.res.patch.lines[hit.line].text, int(hit.b0))
				mx := f32(col) * mw
				if mx < v.hscroll {
					v.hscroll = max(0, mx - mw * 4)
				} else if mx > v.hscroll + code_w - mw * 4 {
					v.hscroll = max(0, mx - code_w * 0.5)
				}
			}
		}
	}
}

// Draws find highlight rectangles for `line_idx` in code area [x, y, w, h].
diff_find_draw_line_hits :: proc(dl: ^Draw_List, df: ^Diff_Find, line_idx: i32, text: string, x, y, w, h, hscroll, mw: f32) {
	k := diff_find_first_hit_on_line(df, line_idx)
	if k < 0 do return
	old := clip_push(dl, Rect{x, y, w, h})
	defer dl.clip = old
	x0 := x - hscroll
	for ; k < len(df.hits) && df.hits[k].line == line_idx; k += 1 {
		hit := df.hits[k]
		c0 := dv_col_of(text, int(hit.b0))
		c1 := dv_col_of(text, int(hit.b1))
		if c1 <= c0 do continue
		hc := k == df.cur ? Color{1.0, 0.78, 0.2, 0.55} : Color{1.0, 0.78, 0.2, 0.22}
		draw_rect(dl, Rect{x0 + f32(c0) * mw, y + 1, f32(c1 - c0) * mw, h - 2}, hc, 3)
	}
}

// Draws the compact floating find bar in the top right of `vp`, matching chat_find.odin.
diff_find_draw_bar :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, df: ^Diff_Find, vp: Rect, mx, my: f32, focused, blocked: bool, out_ime: ^[4]f32) {
	if !df.open do return
	w := min(f32(320), vp.w - 24)
	if w < 180 || vp.h < 50 {
		df.bar_r = {}
		return
	}
	h := f32(34)
	r := Rect{vp.x + vp.w - w - 16, vp.y + 8, w, h}
	df.bar_r = r
	df_glass := glass_enabled() && !glass_workspace_covered()
	df_tok: Glass_Token
	if df_glass {
		df_tok = glass_surface_begin(dl, GLASS_ID_FIND_BAR, r, 9.0)
	} else {
		draw_surface(dl, r, 3, 9.0, th, 2)
	}
	defer if df_glass do glass_surface_end(dl, df_tok)
	bs := f32(24)
	cy := r.y + h * 0.5
	df.close_r = Rect{r.x + r.w - 6 - bs, cy - bs * 0.5, bs, bs}
	df.next_r = Rect{df.close_r.x - 2 - bs, df.close_r.y, bs, bs}
	df.prev_r = Rect{df.next_r.x - 2 - bs, df.close_r.y, bs, bs}

	total := len(df.hits)
	label := ""
	if len(field_str(&df.field)) > 0 {
		label = total == 0 ? tr(app.locale, .No_Matches) : fmt.tprintf(tr(app.locale, .Find_Count), max(df.cur + 1, 1), total)
	}
	lw := len(label) > 0 ? measure_text(label, 12.0, .Regular) : 0
	lx := df.prev_r.x - 8 - lw
	if len(label) > 0 do draw_text_centered_y(dl, label, lx, Rect{lx, r.y, lw + 2, h}, 12.0, th.text_muted, .Regular)

	fx := r.x + 12
	df.field_r = Rect{fx, r.y, max(20, lx - 10 - fx), h}
	on := focused && df.focused && !blocked
	_ = ff_line_draw(dl, df.field_r, &df.field, tr(app.locale, .Find_Placeholder), on, th, &df.ime, 13.0)
	if on && out_ime != nil do out_ime^ = df.ime

	buttons := [3]struct {
		r:    Rect,
		icon: UI_Icon,
		tip:  Str_Id,
		key:  string,
		on:   bool,
	}{
		{df.prev_r, .Chevron_Up, .Find_Previous, "⇧⌘G", total > 0},
		{df.next_r, .Chevron_Down, .Find_Next, "⌘G", total > 0},
		{df.close_r, .X_Close, .Find_Close, "Esc", true},
	}
	for b, i in buttons {
		hov := !blocked && rect_contains(b.r, mx, my)
		if hov && b.on do draw_rect(dl, b.r, th.hover_fill, 6.0)
		col := b.on ? (hov ? th.text : th.text_secondary) : th.text_muted
		draw_ui_icon(dl, b.icon, b.r.x + b.r.w * 0.5, b.r.y + b.r.h * 0.5, 13.0, col)
		tip(b.r, tr(app.locale, b.tip), key_label(b.key), 9300 + i, blocked)
	}
}

diff_find_mouse_down :: proc(df: ^Diff_Find, v: ^Diff_View, x, y: f32) -> bool {
	if !df.open || !rect_contains(df.bar_r, x, y) do return false
	switch {
	case rect_contains(df.close_r, x, y):
		diff_find_close(df)
	case rect_contains(df.prev_r, x, y):
		diff_find_go(df, v, -1)
	case rect_contains(df.next_r, x, y):
		diff_find_go(df, v, 1)
	case:
		df.focused = true
	}
	return true
}

diff_find_handle_key :: proc(df: ^Diff_Find, v: ^Diff_View, ev: Event) -> bool {
	if !df.open || !df.focused do return false
	cmd := (ev.mods & MOD_CMD) != 0
	shift := (ev.mods & MOD_SHIFT) != 0
	if ev.kind == .Key_Down {
		if cmd {
			#partial switch ev.key {
			case .F:
				if !shift {
					_, _ = edit_field_apply(&df.field, .Select_All, false, nil, 0)
					return true
				}
			case .G:
				diff_find_go(df, v, shift ? -1 : 1)
				return true
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
				_ = field_handle_event(&df.field, ev)
				diff_find_refresh(df, v)
				return true
			}
			return false // ⌘C/⌘V/⌘X/⌘A/⌘Z route through edit_commands.odin
		}
		#partial switch ev.key {
		case .Escape:
			diff_find_close(df)
			return true
		case .Enter:
			diff_find_go(df, v, shift ? -1 : 1)
			return true
		case .Tab:
			df.focused = false
			return true
		}
	}
	_ = field_handle_event(&df.field, ev)
	diff_find_refresh(df, v)
	return true
}
