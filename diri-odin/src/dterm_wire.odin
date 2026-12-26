package diri

// Daemon-owned terminals, shared by both ends: the framed stream between the daemon and the app,
// and the terminal snapshot (screens, scrollback, modes, cursor and parser state).
//
// Stream: after a one-line JSON hello from the app, both directions carry frames
//   [u8 type][u32 little-endian length][payload]
// so a snapshot or a resize can sit at an exact point between output bytes.
//
// Snapshot: a versioned binary encoding of everything the parser and renderer read. Two sessions
// that parsed the same bytes encode to the same snapshot, so "identical" is byte equality. Runs of
// equal attributes are stored once and characters as varints (plain text is about a byte per
// cell). An unknown version decodes to false, never to a wrong screen.

import "core:strings"

DTERM_SNAP_MAGIC   :: "DTS2"
// DTS2 followed, after the links, by the session's characters with combining marks
// (terminal_clusters.odin). Sent only to an app that says "clusters" when it attaches; everyone
// else, and the saved file, gets DTS2 with each such character reduced to its first codepoint.
DTERM_SNAP_MAGIC_CLUSTERS :: "DTS3"
DTERM_FRAME_HEADER :: 5
// Builds before 2026-12-18 refuse a snapshot with more links than this. Saved files stay under it,
// and an app that takes more says so when it attaches ("links").
DTERM_LINKS_COMPAT :: 256
DTERM_FRAME_MAX    :: 64 << 20

Dterm_Frame :: enum u8 {
	// daemon -> app
	Snapshot   = 1,
	Data       = 2,
	Exit       = 3, // i32 exit code
	Fg         = 4, // json {pid, exe, argv, cwd}: foreground program (the app has no PTY fd)
	Resize_Ack = 5, // u16 cols, u16 rows: the daemon resized here, between these bytes
	Info       = 6, // json {agent, respawned}: a new program started in the terminal
	// app -> daemon
	Input      = 10,
	Resize     = 11, // u16 cols, u16 rows
	Close      = 12, // end the terminal (kills its process group)
	Meta       = 13, // json {meta, resume, closed, dark}
	Restart    = 14, // ended terminal: start a login shell in it
	Resnap     = 15, // send a snapshot (the app dropped its history while the tab was hidden)
}

dterm_frame_write :: proc(out: ^[dynamic]u8, kind: Dterm_Frame, payload: []u8) {
	n := u32(len(payload))
	append(out, u8(kind), u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24))
	append(out, ..payload)
}

// Next complete frame in `buf` (consumed = bytes used), or ok=false when it needs more bytes.
// bad=true: a frame too large to be real; the caller drops the connection.
dterm_frame_next :: proc(buf: []u8) -> (kind: Dterm_Frame, payload: []u8, consumed: int, ok: bool, bad: bool) {
	if len(buf) < DTERM_FRAME_HEADER do return
	n := int(u32(buf[1]) | u32(buf[2]) << 8 | u32(buf[3]) << 16 | u32(buf[4]) << 24)
	if n > DTERM_FRAME_MAX do return {}, nil, 0, false, true
	if len(buf) < DTERM_FRAME_HEADER + n do return
	return Dterm_Frame(buf[0]), buf[DTERM_FRAME_HEADER:DTERM_FRAME_HEADER + n], DTERM_FRAME_HEADER + n, true, false
}

dterm_u16_pair :: proc(cols, rows: int) -> [4]u8 {
	return {u8(cols), u8(cols >> 8), u8(rows), u8(rows >> 8)}
}

dterm_read_u16_pair :: proc(p: []u8) -> (cols, rows: int, ok: bool) {
	if len(p) < 4 do return
	return int(p[0]) | int(p[1]) << 8, int(p[2]) | int(p[3]) << 8, true
}

// ── Snapshot ──────────────────────────────────────────────────────────────────

@(private = "file")
Snap_W :: struct {
	b: ^[dynamic]u8,
}

@(private = "file")
w_u8 :: proc(w: Snap_W, v: u8) { append(w.b, v) }
@(private = "file")
w_bool :: proc(w: Snap_W, v: bool) { append(w.b, v ? 1 : 0) }
@(private = "file")
w_u32 :: proc(w: Snap_W, v: u32) { append(w.b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)) }
@(private = "file")
w_i64 :: proc(w: Snap_W, v: i64) {
	u := u64(v)
	for i in 0 ..< 8 do append(w.b, u8(u >> (8 * uint(i))))
}
@(private = "file")
w_int :: proc(w: Snap_W, v: int) { w_i64(w, i64(v)) }
@(private = "file")
w_bytes :: proc(w: Snap_W, b: []u8) {
	w_u32(w, u32(len(b)))
	append(w.b, ..b)
}

@(private = "file")
Snap_R :: struct {
	b:              []u8,
	pos:            int,
	bad:            bool,
	last_style:     Term_Style,
	last_norm:      Term_Style,
	last_style_id:  u16,
	has_last_style: bool,
}

@(private = "file")
r_take :: proc(r: ^Snap_R, n: int) -> []u8 {
	if r.bad || n < 0 || r.pos + n > len(r.b) {
		r.bad = true
		return nil
	}
	s := r.b[r.pos:r.pos + n]
	r.pos += n
	return s
}
@(private = "file")
r_u8 :: proc(r: ^Snap_R) -> u8 {
	s := r_take(r, 1)
	return len(s) == 1 ? s[0] : 0
}
@(private = "file")
r_bool :: proc(r: ^Snap_R) -> bool { return r_u8(r) != 0 }
@(private = "file")
r_u32 :: proc(r: ^Snap_R) -> u32 {
	s := r_take(r, 4)
	if len(s) < 4 do return 0
	return u32(s[0]) | u32(s[1]) << 8 | u32(s[2]) << 16 | u32(s[3]) << 24
}
@(private = "file")
r_i64 :: proc(r: ^Snap_R) -> i64 {
	s := r_take(r, 8)
	if len(s) < 8 do return 0
	u: u64
	for i in 0 ..< 8 do u |= u64(s[i]) << (8 * uint(i))
	return i64(u)
}
@(private = "file")
r_int :: proc(r: ^Snap_R) -> int { return int(r_i64(r)) }
@(private = "file")
r_bytes :: proc(r: ^Snap_R, max_len: int) -> []u8 {
	n := int(r_u32(r))
	if n > max_len {
		r.bad = true
		return nil
	}
	return r_take(r, n)
}

@(private = "file")
attr_eq :: #force_inline proc(a, b: Term_Cell) -> bool {
	return a.style == b.style && a.meta == b.meta // style ids are unique per session (terminal_style.odin)
}

@(private = "file")
w_var :: #force_inline proc(w: Snap_W, v: u32) {
	x := v
	for x >= 0x80 {
		append(w.b, u8(x) | 0x80)
		x >>= 7
	}
	append(w.b, u8(x))
}

@(private = "file")
r_var :: #force_inline proc(r: ^Snap_R) -> u32 {
	v: u32
	for shift: uint = 0; shift < 35; shift += 7 {
		if r.pos >= len(r.b) {
			r.bad = true
			return 0
		}
		c := r.b[r.pos]
		r.pos += 1
		v |= u32(c & 0x7f) << shift
		if c < 0x80 do return v
	}
	r.bad = true
	return 0
}

@(private = "file")
put_var :: #force_inline proc(dst: [^]u8, pos: ^int, v: u32) {
	x := v
	p := pos^
	#no_bounds_check for x >= 0x80 {
		dst[p] = u8(x) | 0x80
		p += 1
		x >>= 7
	}
	#no_bounds_check dst[p] = u8(x)
	pos^ = p + 1
}

// Cells: the count, then runs of equal attributes ([length][attributes]), then every character as
// a varint (one byte for ASCII). A row of plain text is about one byte per cell.
@(private = "file")
w_cells :: proc(w: Snap_W, ts: ^Term_Session, cells: []Term_Cell, links: []u16, clusters: bool) {
	n := len(cells)
	w_var(w, u32(n))
	i := 0
	run_buf: [32]u8
	#no_bounds_check for i < n {
		j := i + 1
		ci := cells[i]
		for j < n && attr_eq(cells[j], ci) do j += 1
		a := term_cell_attrs(ts, ci) // the wire carries attributes, never this session's style ids
		rp := 0
		put_var(&run_buf[0], &rp, u32(j - i))
		put_var(&run_buf[0], &rp, a.fg)
		put_var(&run_buf[0], &rp, a.bg)
		put_var(&run_buf[0], &rp, a.ul_color)
		put_var(&run_buf[0], &rp, u32(ci.soft_wrap ? a.flags | TERM_FLAG_SOFT_WRAP : a.flags))
		run_buf[rp] = u8(a.ul_style)
		rp += 1
		put_var(&run_buf[0], &rp, u32(term_link_remapped(links, ci.link_id)))
		append(w.b, ..run_buf[:rp])
		i = j
	}
	if n > 0 {
		base := len(w.b)
		non_zero_resize(w.b, base + n * 5)
		dst := raw_data(w.b^)
		pos := base
		#no_bounds_check for k in 0 ..< n {
			x := u32(cells[k].ch)
			if x < 0x80 {
				dst[pos] = u8(x)
				pos += 1
			} else {
				if !clusters && x >= u32(TERM_CLUSTER_BASE) do x = u32(term_cell_base_rune(ts, rune(x)))
				for x >= 0x80 {
					dst[pos] = u8(x) | 0x80
					pos += 1
					x >>= 7
				}
				dst[pos] = u8(x)
				pos += 1
			}
		}
		non_zero_resize(w.b, pos)
	}
}

@(private = "file")
r_cells :: proc(r: ^Snap_R, ts: ^Term_Session, out: ^[dynamic]Term_Cell, max_cells: int) {
	n := int(r_var(r))
	if r.bad || n < 0 || n > max_cells {
		r.bad = true
		return
	}
	non_zero_resize(out, n)
	dst := raw_data(out^)
	i := 0
	for i < n && !r.bad {
		run := int(r_var(r))
		a := Term_Style{
			fg       = r_var(r),
			bg       = r_var(r),
			ul_color = r_var(r),
			flags    = u16(r_var(r)),
			ul_style = Term_Underline_Style(r_u8(r)),
		}
		link := u16(r_var(r))
		sid: u16
		if a == {} {
			sid = 0
		} else if r.has_last_style && a == r.last_style && int(r.last_style_id) < len(ts.styles) && ts.styles[r.last_style_id] == r.last_norm {
			sid = r.last_style_id
		} else {
			sid = term_style_intern(ts, a)
			r.last_style = a
			r.last_style_id = sid
			r.last_norm = int(sid) < len(ts.styles) ? ts.styles[sid] : Term_Style{}
			r.has_last_style = true
		}
		c := Term_Cell{style = sid}
		c.link_id = link if int(link) <= len(ts.hyperlinks) else 0
		c.wide_lead = a.flags & TERM_FLAG_WIDE_LEAD != 0
		c.wide_cont = a.flags & TERM_FLAG_WIDE_CONT != 0
		c.soft_wrap = a.flags & TERM_FLAG_SOFT_WRAP != 0
		if run <= 0 || i + run > n {
			r.bad = true
			return
		}
		#no_bounds_check for k in i ..< i + run do dst[k] = c
		i += run
	}
	if r.bad || i != n {
		r.bad = true
		return
	}
	if n == 0 do return
	src := r.b
	src_len := len(src)
	pos := r.pos
	if pos + n > src_len {
		r.bad = true
		return
	}
	#no_bounds_check for k in 0 ..< n {
		b0 := src[pos]
		if b0 < 0x80 {
			dst[k].ch = rune(b0)
			pos += 1
		} else {
			r.pos = pos
			dst[k].ch = rune(r_var(r))
			if r.bad do return
			pos = r.pos
			if pos + (n - 1 - k) > src_len {
				r.bad = true
				return
			}
		}
	}
	r.pos = pos
}

@(private = "file")
w_screen :: proc(w: Snap_W, ts: ^Term_Session, sc: ^Term_Screen, links: []u16, clusters: bool) {
	w_int(w, sc.cols)
	w_int(w, sc.rows)
	w_int(w, sc.cur_x)
	w_int(w, sc.cur_y)
	w_bool(w, sc.wrap_next)
	w_int(w, sc.scroll_top)
	w_int(w, sc.scroll_bottom)
	w_int(w, sc.saved_x)
	w_int(w, sc.saved_y)
	w_u32(w, sc.saved_fg)
	w_u32(w, sc.saved_bg)
	w_u32(w, sc.saved_ul_col)
	w_u32(w, u32(sc.saved_flags))
	w_u8(w, u8(sc.saved_ul_sty))
	w_cells(w, ts, sc.cells[:], links, clusters)
}

@(private = "file")
r_screen :: proc(r: ^Snap_R, ts: ^Term_Session, sc: ^Term_Screen) {
	cols := r_int(r)
	rows := r_int(r)
	if cols < 1 || rows < 1 || cols > 4096 || rows > 4096 {
		r.bad = true
		return
	}
	term_screen_init(sc, cols, rows)
	sc.cols = cols
	sc.rows = rows
	sc.cur_x = r_int(r)
	sc.cur_y = r_int(r)
	sc.wrap_next = r_bool(r)
	sc.scroll_top = r_int(r)
	sc.scroll_bottom = r_int(r)
	sc.saved_x = r_int(r)
	sc.saved_y = r_int(r)
	sc.saved_fg = r_u32(r)
	sc.saved_bg = r_u32(r)
	sc.saved_ul_col = r_u32(r)
	sc.saved_flags = u16(r_u32(r))
	sc.saved_ul_sty = Term_Underline_Style(r_u8(r))
	r_cells(r, ts, &sc.cells, cols * rows)
	if !r.bad && len(sc.cells) != cols * rows do r.bad = true
	if !r.bad {
		sc.cur_x = clamp(sc.cur_x, 0, cols - 1)
		sc.cur_y = clamp(sc.cur_y, 0, rows - 1)
		sc.scroll_top = clamp(sc.scroll_top, 0, rows - 1)
		sc.scroll_bottom = clamp(sc.scroll_bottom, sc.scroll_top, rows - 1)
	}
}

// `max_links`: the most links the reader takes; past it the ones furthest back become plain text.
// `clusters`: the reader takes DTS3 (characters keep their combining marks).
dterm_snapshot_encode :: proc(ts: ^Term_Session, out: ^[dynamic]u8, max_links := DTERM_LINKS_COMPAT, clusters := false) {
	total_cells := len(ts.primary.cells) + len(ts.alt.cells)
	for &line in ts.sb_lines do total_cells += len(line)
	reserve(out, len(out) + total_cells + total_cells / 4 + 4096)
	links := term_links_remap(ts, max_links)
	w := Snap_W{b = out}
	with_clusters := clusters && len(ts.clusters) > 0
	append(out, ..transmute([]u8)string(with_clusters ? DTERM_SNAP_MAGIC_CLUSTERS : DTERM_SNAP_MAGIC))
	w_bool(w, ts.use_alt)
	w_bool(w, ts.cursor_visible)
	w_u8(w, u8(ts.cursor_shape))
	w_bool(w, ts.cursor_blink)
	w_bool(w, ts.app_cursor_keys)
	w_bool(w, ts.origin_mode)
	w_bool(w, ts.autowrap)
	w_bool(w, ts.insert_mode)
	w_bool(w, ts.focus_events)
	w_bool(w, ts.alt_scroll)
	w_bool(w, ts.bracketed_paste)
	w_bool(w, ts.sync_output)
	w_u8(w, u8(ts.mouse_tracking))
	w_bool(w, ts.mouse_sgr)
	w_u32(w, ts.pen_fg)
	w_u32(w, ts.pen_bg)
	w_u32(w, ts.pen_ul_color)
	w_u32(w, u32(ts.pen_flags))
	w_u8(w, u8(ts.pen_ul_style))
	w_u32(w, u32(term_link_remapped(links, ts.active_link_id)))
	w_u32(w, u32(ts.last_printed_rune))
	for i in 0 ..< len(ts.tab_stops) do w_bool(w, ts.tab_stops[i])
	// parser state: an upgrade can land in the middle of an escape sequence
	w_u8(w, u8(ts.parse_state))
	w_bytes(w, ts.csi_buf[:ts.csi_len])
	w_bytes(w, ts.osc_buf[:ts.osc_len])
	w_bytes(w, ts.utf8_buf[:ts.utf8_len])
	w_int(w, ts.utf8_need)
	w_bytes(w, ts.osc_big[:])
	// OSC facts the app shows
	w_bytes(w, ts.osc_title_buf[:ts.osc_title_len])
	w_bytes(w, ts.osc_cwd_buf[:ts.osc_cwd_len])
	w_int(w, ts.osc_progress_state)
	w_int(w, ts.osc_progress_pct)
	w_bool(w, ts.has_osc_progress)
	w_u8(w, u8(ts.osc133_state))
	w_int(w, ts.osc133_exit_code)
	nl := u32(0)
	for id in links do if id != 0 do nl += 1
	w_u32(w, nl)
	for h, i in ts.hyperlinks do if links[i + 1] != 0 do w_bytes(w, transmute([]u8)h)
	if with_clusters {
		w_u32(w, u32(len(ts.clusters)))
		for c in ts.clusters do w_bytes(w, transmute([]u8)c)
	}
	w_screen(w, ts, &ts.primary, links, with_clusters)
	w_screen(w, ts, &ts.alt, links, with_clusters)
	w_u32(w, u32(len(ts.sb_lines)))
	for &line in ts.sb_lines do w_cells(w, ts, line[:], links, with_clusters)
}

// Resets the parts of `ts` a snapshot describes and fills them from `data`. The session's PTY
// link, status, selection and other app-side fields are left alone. False on a malformed or
// unknown snapshot (the session is then a blank screen of its old size).
dterm_snapshot_apply :: proc(ts: ^Term_Session, data: []u8) -> bool {
	cols, rows := ts.primary.cols, ts.primary.rows
	term_screen_destroy(&ts.primary)
	term_screen_destroy(&ts.alt)
	term_screen_destroy(&ts.sync_snapshot)
	ts.implicit_sync = false
	ts.has_sync_snapshot = false
	for &line in ts.sb_lines do delete(line)
	clear(&ts.sb_lines)
	for uri in ts.hyperlinks do delete(uri)
	clear(&ts.hyperlinks)
	term_clusters_clear(ts)
	clear(&ts.osc_big)
	ts.scroll_offset = 0
	term_clear_selection(ts)

	r := Snap_R{b = data}
	has_clusters := len(data) >= 4 && string(data[:4]) == DTERM_SNAP_MAGIC_CLUSTERS
	if len(data) < 4 || (string(data[:4]) != DTERM_SNAP_MAGIC && !has_clusters) {
		r.bad = true
	} else {
		r.pos = 4
	}
	if !r.bad {
		ts.use_alt = r_bool(&r)
		ts.cursor_visible = r_bool(&r)
		ts.cursor_shape = Term_Cursor_Shape(clamp(int(r_u8(&r)), 0, 2))
		ts.cursor_blink = r_bool(&r)
		ts.app_cursor_keys = r_bool(&r)
		ts.origin_mode = r_bool(&r)
		ts.autowrap = r_bool(&r)
		ts.insert_mode = r_bool(&r)
		ts.focus_events = r_bool(&r)
		ts.alt_scroll = r_bool(&r)
		ts.bracketed_paste = r_bool(&r)
		ts.sync_output = r_bool(&r)
		ts.mouse_tracking = Term_Mouse_Tracking(clamp(int(r_u8(&r)), 0, 3))
		ts.mouse_sgr = r_bool(&r)
		ts.pen_fg = r_u32(&r)
		ts.pen_bg = r_u32(&r)
		ts.pen_ul_color = r_u32(&r)
		ts.pen_flags = u16(r_u32(&r))
		ts.pen_ul_style = Term_Underline_Style(r_u8(&r))
		ts.active_link_id = u16(r_u32(&r))
		ts.last_printed_rune = rune(r_u32(&r))
		for i in 0 ..< len(ts.tab_stops) do ts.tab_stops[i] = r_bool(&r)
		ts.parse_state = Term_Parse_State(clamp(int(r_u8(&r)), 0, int(max(Term_Parse_State))))
		ts.csi_len = copy(ts.csi_buf[:], r_bytes(&r, len(ts.csi_buf)))
		ts.osc_len = copy(ts.osc_buf[:], r_bytes(&r, len(ts.osc_buf)))
		ts.utf8_len = copy(ts.utf8_buf[:], r_bytes(&r, len(ts.utf8_buf)))
		ts.utf8_need = clamp(r_int(&r), 0, 4)
		append(&ts.osc_big, ..r_bytes(&r, 16 << 20))
		ts.osc_title_len = copy(ts.osc_title_buf[:], r_bytes(&r, len(ts.osc_title_buf)))
		ts.osc_cwd_len = copy(ts.osc_cwd_buf[:], r_bytes(&r, len(ts.osc_cwd_buf)))
		ts.osc_progress_state = r_int(&r)
		ts.osc_progress_pct = r_int(&r)
		ts.has_osc_progress = r_bool(&r)
		ts.osc133_state = Osc133_State(clamp(int(r_u8(&r)), 0, int(max(Osc133_State))))
		ts.osc133_exit_code = r_int(&r)
		nh := int(r_u32(&r))
		if nh > TERM_MAX_HYPERLINKS do r.bad = true
		if !r.bad && nh > 0 do reserve(&ts.hyperlinks, nh)
		for _ in 0 ..< nh {
			if r.bad do break
			append(&ts.hyperlinks, strings.clone(string(r_bytes(&r, 8192))))
		}
		if has_clusters {
			nc := int(r_u32(&r))
			if nc > TERM_CLUSTER_MAX do r.bad = true
			for i in 0 ..< nc {
				if r.bad do break
				c := strings.clone(string(r_bytes(&r, TERM_CLUSTER_BYTES)))
				append(&ts.clusters, c)
				ts.cluster_ids[c] = u32(i)
			}
		}
		r_screen(&r, ts, &ts.primary)
		r_screen(&r, ts, &ts.alt)
		nl := int(r_u32(&r))
		if nl > TERM_SCROLLBACK_MAX + TERM_SCROLLBACK_TRIM do r.bad = true
		if !r.bad && nl > 0 do reserve(&ts.sb_lines, nl)
		for _ in 0 ..< nl {
			if r.bad do break
			line := make([dynamic]Term_Cell)
			r_cells(&r, ts, &line, 4096)
			append(&ts.sb_lines, line)
		}
		if !r.bad && r.pos != len(data) do r.bad = true
	}
	if r.bad {
		for &line in ts.sb_lines do delete(line)
		clear(&ts.sb_lines)
		for uri in ts.hyperlinks do delete(uri)
		clear(&ts.hyperlinks)
		term_clusters_clear(ts)
		term_screen_destroy(&ts.primary)
		term_screen_destroy(&ts.alt)
		term_screen_init(&ts.primary, cols, rows)
		term_screen_init(&ts.alt, cols, rows)
		ts.use_alt = false
		ts.parse_state = .Ground
		ts.csi_len, ts.osc_len, ts.utf8_len, ts.utf8_need = 0, 0, 0, 0
		ts.dirty = true
		return false
	}
	ts.dirty = true
	ts.content_seq += 1
	return true
}

// Byte-equality check used by tests and the reattach path.
dterm_snapshots_equal :: proc(a, b: ^Term_Session) -> bool {
	x := make([dynamic]u8, 0, 4096, context.temp_allocator)
	y := make([dynamic]u8, 0, 4096, context.temp_allocator)
	dterm_snapshot_encode(a, &x, TERM_MAX_HYPERLINKS, true)
	dterm_snapshot_encode(b, &y, TERM_MAX_HYPERLINKS, true)
	return string(x[:]) == string(y[:])
}
