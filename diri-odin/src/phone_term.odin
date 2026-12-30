package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:thread"
import "core:unicode/utf8"

// Terminals on the phone. The terminal thread stays the only owner of a terminal: a stream's
// connection thread is told that something changed, asks for a copy of the visible cells when the
// phone can take one, and works out the difference itself. So a slow phone asks less often and
// always gets the screen as it is now; nothing queues up behind it.

PHONE_FRAME_MS :: 16 // at most ~60 frames a second; the first change after a pause goes at once

Phone_Cell :: struct {
	ch:     rune, // 0 = blank
	fg, bg: u32,  // PHONE_RGB | 0xRRGGBB, or 0 for the default colour
	a:      u8,
	cont:   bool, // right half of a wide character
	wrap:   bool, // on a row's last cell: the line carries on in the next row
}
PHONE_RGB :: u32(0xFF000000)

PHONE_BOLD :: u8(1)
PHONE_DIM :: u8(2)
PHONE_ITALIC :: u8(4)
PHONE_UNDERLINE :: u8(8)
PHONE_INVERSE :: u8(16)
PHONE_STRIKE :: u8(32)
PHONE_HIDDEN :: u8(64)

// A screen as the phone sees it. Owned by one connection thread and reused between frames.
Phone_Grid :: struct {
	cols, rows: int,
	cells:      [dynamic]Phone_Cell,
	history:    int,
	gen:        u64, // changes when lines already in the history became something else
	cx, cy:     int,
	cvis:       bool,
	cshape:     Term_Cursor_Shape,
	alt, app_cursor, paste, mouse: bool,
	exited:     bool,
	exit_code:  int,
	gone:       bool, // no such session (any more)
	hold:       bool, // mid-redraw: look again in a moment
}

phone_grid_destroy :: proc(g: ^Phone_Grid) {
	delete(g.cells)
	g^ = {}
}

// What the gateway keeps per daemon terminal (Dterm.ph). Terminal thread only.
Phone_Term :: struct {
	known:      bool,
	due_ms:     i64, // status and name: look then (0 = nothing pending)
	settle_ms:  i64, // keep looking until then, so "done" is noticed after output stops
	title_hash: u64,
	row_hash:   u64,
	mac_cols, mac_rows: int, // the size to give back (0 = the phone didn't change it)
	seen:       bool, // finished, and somebody looked
	turns:      int,
	updated:    i64,  // unix seconds of the last status change
	sync_ms:    i64,
}

// The terminal thread's facts for the session list, copied out under a lock.
Phone_Term_Row :: struct {
	id, cwd, title, project, resume: string, // heap
	launch, agent: Tui_Agent_Kind, // what the row is, and what runs in it now
	status:     Term_Status,
	question:   bool, // Needs_Attention asks something rather than for permission
	ended:      bool,
	exit_code:  int,
	seen:       bool,
	created, updated, sort_ts: i64,
	turns:      int,
	parent:     string, // heap
}

@(private = "file")
g_ended: [dynamic]string // ids closed for good, under g_rows_mu
@(private = "file")
g_rows: [dynamic]Phone_Term_Row
@(private = "file")
g_rows_mu: sync.Mutex

@(private = "file")
row_free :: proc(r: ^Phone_Term_Row) {
	delete(r.id)
	delete(r.cwd)
	delete(r.title)
	delete(r.project)
	delete(r.resume)
	delete(r.parent)
}

phone_term_rows :: proc(allocator := context.temp_allocator) -> []Phone_Term_Row {
	sync.mutex_guard(&g_rows_mu)
	out := make([]Phone_Term_Row, len(g_rows), allocator)
	for r, i in g_rows {
		out[i] = r
		out[i].id = strings.clone(r.id, allocator)
		out[i].cwd = strings.clone(r.cwd, allocator)
		out[i].title = strings.clone(r.title, allocator)
		out[i].project = strings.clone(r.project, allocator)
		out[i].resume = strings.clone(r.resume, allocator)
		out[i].parent = strings.clone(r.parent, allocator)
	}
	return out
}

phone_term_ended :: proc(allocator := context.temp_allocator) -> []string {
	sync.mutex_guard(&g_rows_mu)
	out := make([]string, len(g_ended), allocator)
	for s, i in g_ended do out[i] = strings.clone(s, allocator)
	return out
}

phone_dterm_settle :: proc() { // the gateway stopped
	sync.mutex_guard(&g_rows_mu)
	for &r in g_rows do row_free(&r)
	delete(g_rows)
	g_rows = nil
	for s in g_ended do delete(s)
	delete(g_ended)
	g_ended = nil
}

// ── Terminal thread hooks (dterm_daemon.odin) ────────────────────────────────

phone_term_output :: proc(t: ^Dterm) {
	if !phone_running() do return
	now := dterm_now_ms()
	if t.ph.due_ms == 0 do t.ph.due_ms = now + 200
	t.ph.settle_ms = now + 2600
	phone_notify(.Term, t.id)
}

phone_term_changed :: proc(t: ^Dterm) {
	if !phone_running() do return
	t.ph.due_ms = max(1, dterm_now_ms())
	phone_notify(.Term, t.id)
}

// The Mac's user typed here: it has been seen, and a size the phone chose goes back.
phone_term_mac_input :: proc(t: ^Dterm, bytes: []u8) {
	t.ph.seen = true
	if len(bytes) > 0 && bytes[0] != 0x1b do phone_login_typed_here(t.id) // not a mouse or focus report
	if t.ph.mac_cols == 0 do return
	c, r := t.ph.mac_cols, t.ph.mac_rows
	t.ph.mac_cols, t.ph.mac_rows = 0, 0
	phone_dterm_resize(t, c, r)
	phone_term_changed(t)
}

// The Mac chose a size of its own: nothing to hand back any more.
phone_term_mac_resize :: proc(t: ^Dterm) {
	if t.ph.mac_cols == 0 do return
	t.ph.mac_cols, t.ph.mac_rows = 0, 0
	phone_term_changed(t)
}

phone_term_timeout :: proc(now: i64, timeout: i32) -> i32 {
	if !phone_running() do return timeout
	out := timeout
	for t in g_dterm.terms {
		if t.ph.due_ms == 0 && t.ph.known do continue
		left := t.ph.known ? i32(clamp(t.ph.due_ms - now, 0, 10_000)) : 0
		out = out < 0 ? left : min(out, left)
	}
	return out
}

phone_term_tick :: proc(now: i64) {
	if !phone_running() do return
	phone_run_calls(&g_phone.term_q, nil)
	changed := false
	for t in g_dterm.terms {
		if t.ph.known && (t.ph.due_ms == 0 || now < t.ph.due_ms) do continue
		term_look(t, now)
		t.ph.due_ms = now < t.ph.settle_ms ? now + 350 : 0
		h := term_row_hash(t)
		if h != t.ph.row_hash || !t.ph.known do changed = true
		t.ph.row_hash = h
		t.ph.known = true
	}
	n := 0
	for t in g_dterm.terms do if !t.closed do n += 1
	if !changed && n == len(g_rows) && fam_closed_count() == len(g_ended) do return
	fresh := make([dynamic]Phone_Term_Row, 0, n)
	for t in g_dterm.terms do if !t.closed do append(&fresh, term_row(t))
	sync.mutex_lock(&g_rows_mu)
	for &r in g_rows do row_free(&r)
	delete(g_rows)
	g_rows = fresh
	for s in g_ended do delete(s)
	clear(&g_ended)
	fam_closed_copy(&g_ended)
	sync.mutex_unlock(&g_rows_mu)
	phone_list_changed()
}

// The status every reader of this terminal shares (fam_eval), looked at now.
@(private = "file")
term_look :: proc(t: ^Dterm, now: i64) {
	ts := t.ts
	if ts == nil || !t.running do return
	sec := fam_sec(now)
	th := title_fnv(term_osc_title(ts))
	if th != t.ph.title_hash {
		t.ph.title_hash = th
		ts.tn.title_set_sec = sec // fed without a clock: the title is as new as this look
	}
	ts.tn.checked_sec = min(ts.tn.checked_sec, sec - 1) // look at the foreground program now, not later
	ts.tn.due_sec = 0
	fam_eval(t, now)
}

// From fam_eval, when the status became another one.
phone_term_status :: proc(t: ^Dterm) {
	ts := t.ts
	t.ph.updated = diri_now_unix()
	#partial switch ts.status {
	case .Working: t.ph.seen = false
	case .Done:
		t.ph.seen = false
		if ts.agent_kind != .Shell {
			t.ph.turns += 1
			if phone_running() do phone_turn_finished(t.id, t.ph.turns)
		}
	}
	if phone_running() && t.ph.due_ms == 0 do t.ph.due_ms = max(1, dterm_now_ms())
}

@(private = "file")
title_fnv :: proc(s: string) -> u64 {
	h := u64(14695981039346656037)
	for i in 0 ..< len(s) do h = (h ~ u64(s[i])) * 1099511628211
	return h
}

@(private = "file")
term_title :: proc(t: ^Dterm, meta: json.Object) -> string {
	ts := t.ts
	lbl := ""
	if t.running && ts.tn.valid {
		p := ts.tn.prog
		if p.agent == .Shell && ts.agent_kind != .Shell && !p.at_shell do p.agent = ts.agent_kind
		lbl = strings.clone(term_label_compose(&p, term_fg_title(ts), dterm_live_cwd(t), term_home_dir()), context.temp_allocator)
	} else if ts.agent_kind != .Shell do lbl = term_title_clean(term_osc_title(ts))
	if len(lbl) == 0 do lbl = json_obj_str(meta, "title", "")
	if len(lbl) == 0 do lbl = tui_agent_display_name(t.agent)
	return lbl
}

@(private = "file")
term_meta :: proc(t: ^Dterm) -> json.Object {
	v, err := json.parse(transmute([]u8)t.meta, allocator = context.temp_allocator)
	if err != .None do return nil
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
term_row_hash :: proc(t: ^Dterm) -> u64 {
	m := term_meta(t)
	return title_fnv(fmt.tprintf("%s|%s|%s|%s|%v|%v|%v|%v|%v|%v|%v|%d|%v", t.fam.parent, term_title(t, m), dterm_live_cwd(t), t.meta,
		t.agent, t.ts.agent_kind, t.ts.status, t.ts.reducer.screen_belief, t.running, t.exited, t.ph.seen, t.ph.turns, t.closed))
}

@(private = "file")
term_row :: proc(t: ^Dterm) -> Phone_Term_Row {
	m := term_meta(t)
	ts := json_obj_i64(m, "ts", t.created)
	return {
		id = strings.clone(t.id), cwd = strings.clone(dterm_live_cwd(t)), title = strings.clone(term_title(t, m)),
		project = strings.clone(json_obj_str(m, "project", "")), resume = strings.clone(t.resume),
		launch = t.agent, agent = t.ts.agent_kind, status = t.ts.status,
		question = t.ts.reducer.screen_belief == .Blocked_Question,
		ended = t.exited && !t.running, exit_code = int(t.exit_code), seen = t.ph.seen,
		created = t.created, updated = max(t.ph.updated, t.created), sort_ts = max(ts, t.created), turns = t.ph.turns,
		parent = strings.clone(t.fam.parent),
	}
}

// ── Copying a screen ─────────────────────────────────────────────────────────

@(private = "file")
cell_copy :: #force_inline proc(ts: ^Term_Session, c: Term_Cell) -> (o: Phone_Cell) {
	if c.wide_cont do return {cont = true, wrap = c.soft_wrap}
	o.wrap = c.soft_wrap
	o.ch = c.ch == ' ' ? 0 : term_cell_base_rune(ts, c.ch) // the phone grid has no room for marks
	if c.style == 0 do return
	s := term_cell_attrs(ts, c)
	if s.flags & TERM_FLAG_FG_CUSTOM != 0 do o.fg = PHONE_RGB | (s.fg & 0xFFFFFF)
	if s.flags & TERM_FLAG_BG_CUSTOM != 0 do o.bg = PHONE_RGB | (s.bg & 0xFFFFFF)
	if s.flags & TERM_FLAG_BOLD != 0 do o.a |= PHONE_BOLD
	if s.flags & TERM_FLAG_DIM != 0 do o.a |= PHONE_DIM
	if s.flags & TERM_FLAG_ITALIC != 0 do o.a |= PHONE_ITALIC
	if s.flags & TERM_FLAG_UNDERLINE != 0 do o.a |= PHONE_UNDERLINE
	if s.flags & TERM_FLAG_INVERSE != 0 do o.a |= PHONE_INVERSE
	if s.flags & TERM_FLAG_STRIKE != 0 do o.a |= PHONE_STRIKE
	if s.flags & TERM_FLAG_HIDDEN != 0 do o.a |= PHONE_HIDDEN
	return
}

// Called by whoever owns `ts`. `held_ms` is how long the program has been inside one redraw.
phone_grid_capture :: proc(ts: ^Term_Session, g: ^Phone_Grid, held_ms: i64) {
	sc := term_active_screen(ts)
	if ts.sync_output && ts.has_sync_snapshot && len(ts.sync_snapshot.cells) > 0 && held_ms < 500 {
		sc = &ts.sync_snapshot // the last whole frame, not a half-drawn one
		g.hold = true
	} else {
		g.hold = false
	}
	g.cols, g.rows = sc.cols, sc.rows
	resize(&g.cells, sc.cols * sc.rows)
	for c, i in sc.cells[:sc.cols * sc.rows] do g.cells[i] = cell_copy(ts, c)
	g.history = ts.use_alt ? 0 : len(ts.sb_lines)
	g.gen = u64(ts.sb_gen) << 1 | (ts.use_alt ? 1 : 0)
	g.cx, g.cy = clamp(sc.cur_x, 0, sc.cols - 1), clamp(sc.cur_y, 0, sc.rows - 1)
	g.cvis, g.cshape = ts.cursor_visible, ts.cursor_shape
	g.alt, g.app_cursor, g.paste = ts.use_alt, ts.app_cursor_keys, ts.bracketed_paste
	g.mouse = ts.mouse_tracking != .Off
}

// Rows [lo, hi) of the history, as cells with a length per row.
Phone_History :: struct {
	before, limit: int,
	start, size:   int,
	cells:         [dynamic]Phone_Cell, // heap
	ends:          [dynamic]int,
	gone:          bool,
}

phone_history_copy :: proc(ts: ^Term_Session, h: ^Phone_History) {
	h.size = ts.use_alt ? 0 : len(ts.sb_lines)
	hi := clamp(h.before, 0, h.size)
	lo := max(0, hi - h.limit)
	h.start = lo
	for line in ts.sb_lines[lo:hi] {
		for c in line do append(&h.cells, cell_copy(ts, c))
		append(&h.ends, len(h.cells))
	}
}

Phone_Term_Req :: struct {
	id:      string,
	grid:    ^Phone_Grid,
	history: ^Phone_History,
	start:   bool, // start a terminal restored from disk, as showing it on the Mac does
	// input
	bytes:   []u8,
	key:     string, // ledger
	cols, rows: int,
	refit:   bool,
	wheel:   int, // lines, negative = down
	col, row: int,
	seen, end_it: bool,
	// out
	found, ok, ended, has_app, paste: bool,
	size_c, size_r: int,
	why:     string, // temp: it couldn't be opened, in words for the person
	far:     bool,   // `why` is about the host
	asleep:  bool,   // `start` waits for a look at who else runs its conversation (phone_term_do)
	checked: bool,
	d1:      string, // found running in Diri 1.0, as this session there
}

@(private = "file")
do_term :: proc(_: ^Daemon, q: ^Phone_Term_Req) {
	t := phone_dterm_find(q.id)
	if t == nil || t.ts == nil || t.closed do return
	q.found = true
	q.has_app = t.conn >= 0
	if q.start && !t.running && !t.exited {
		if !q.checked && len(t.resume) > 0 {
			q.asleep = true
			return
		}
		if len(q.d1) > 0 && len(t.d1_sid) == 0 {
			delete(t.d1_sid)
			t.d1_sid = strings.clone(q.d1)
		}
		_ = phone_dterm_start(t)
		phone_term_changed(t)
	}
	q.ended = !t.running
	q.ok = true
	ts := t.ts
	q.paste = ts.bracketed_paste
	if len(q.bytes) > 0 {
		if !t.running || (ts.master_fd < 0 && t.d1 == nil) do q.ok = false
		else {
			phone_dterm_input(t, q.bytes)
			phone_ledger_add(q.key)
			t.ph.seen = true
			t.ph.due_ms = dterm_now_ms() + 100
			t.ph.settle_ms = dterm_now_ms() + 2600
		}
	}
	if q.wheel != 0 && t.running do term_wheel(t, q)
	if q.cols > 0 {
		if t.ph.mac_cols == 0 do t.ph.mac_cols, t.ph.mac_rows = ts.primary.cols, ts.primary.rows
		phone_dterm_resize(t, q.cols, q.rows)
		phone_notify(.Term, t.id)
	}
	if q.refit && t.ph.mac_cols > 0 {
		c, r := t.ph.mac_cols, t.ph.mac_rows
		t.ph.mac_cols, t.ph.mac_rows = 0, 0
		phone_dterm_resize(t, c, r)
		phone_notify(.Term, t.id)
	}
	if q.seen {
		t.ph.seen = true
		if ts.status == .Done do ts.status = .Idle
		ts.has_unread_notify = false
		t.ph.due_ms = max(1, dterm_now_ms())
	}
	q.size_c, q.size_r = ts.primary.cols, ts.primary.rows
	if q.grid != nil {
		now := dterm_now_ms()
		if !ts.sync_output do t.ph.sync_ms = 0
		else if t.ph.sync_ms == 0 do t.ph.sync_ms = now
		phone_grid_capture(ts, q.grid, t.ph.sync_ms > 0 ? now - t.ph.sync_ms : 0)
		q.grid.exited = t.exited && !t.running
		q.grid.exit_code = int(t.exit_code)
	}
	if q.history != nil do phone_history_copy(ts, q.history)
	if q.end_it {
		id := strings.clone(t.id, context.temp_allocator)
		fam_close(t) // dterm_family.odin
		phone_notify(.Term, id)
	}
}

@(private = "file")
term_wheel :: proc(t: ^Dterm, q: ^Phone_Term_Req) {
	phone_dterm_input(t, phone_wheel_bytes(t.ts, q.wheel, q.col, q.row))
}

// What a wheel sends to the program: mouse reports when it asked for them, arrows on a full
// screen. A plain shell gets nothing: its history is scrolled on the phone.
phone_wheel_bytes :: proc(ts: ^Term_Session, lines, col, row: int) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	buf: [64]u8
	up := lines > 0
	n := abs(lines)
	if ts.mouse_tracking != .Off {
		for _ in 0 ..< n do append(&out, ..term_encode_mouse_event(ts.mouse_tracking, ts.mouse_sgr, up ? .Wheel_Up : .Wheel_Down, .Left, 0, col, row, buf[:]))
	} else if ts.use_alt {
		for n > 0 {
			k := min(n, 10)
			append(&out, ..term_encode_alt_scroll(ts, up, k, buf[:]))
			n -= k
		}
	}
	return out[:]
}

// A request about one terminal, local or on a host.
phone_term_do :: proc(q: ^Phone_Term_Req) -> bool {
	if strings.has_prefix(q.id, REMOTE_ID_PREFIX) do return phone_remote_do(q)
	if !phone_term_thread_do(q) do return false
	if q.asleep { // saved before the daemon restarted
		q.asleep, q.checked = false, true
		for t in phone_term_rows() do if t.id == q.id do q.d1, q.why = phone_runs_elsewhere(t.launch, t.resume, "", false)
		return len(q.why) > 0 ? true : phone_term_thread_do(q)
	}
	return q.found ? true : phone_d1_do(q) // phone_d1.odin: from Diri 1.0, not opened yet
}

phone_term_thread_do :: proc(q: ^Phone_Term_Req) -> bool {
	return phone_on_term(q, do_term)
}

// ── Grid JSON ────────────────────────────────────────────────────────────────

@(private = "file")
write_color :: proc(sb: ^strings.Builder, c: u32) {
	if c == 0 do strings.write_string(sb, "null")
	else do fmt.sbprintf(sb, `"#%06x"`, c & 0xFFFFFF)
}

// {"runs":[{t,fg,bg,a}],"wrapped":false}; a wide character counts once, blank tails are dropped.
// "wrapped": the line carries on in the next row; blanks at its end are then part of it.
phone_line_json :: proc(sb: ^strings.Builder, cells: []Phone_Cell) {
	end := len(cells)
	for end > 0 {
		c := cells[end - 1]
		if c.wrap || c.ch != 0 || c.cont || c.bg != 0 || c.a & (PHONE_INVERSE | PHONE_UNDERLINE | PHONE_STRIKE) != 0 do break
		end -= 1
	}
	strings.write_string(sb, `{"runs":[`)
	i := 0
	text := strings.builder_make(0, 256, context.temp_allocator)
	for i < end {
		c := cells[i]
		if i > 0 do strings.write_byte(sb, ',')
		strings.builder_reset(&text)
		j := i
		for j < end {
			k := cells[j]
			if !k.cont {
				if k.fg != c.fg || k.bg != c.bg || k.a != c.a do break
				r := k.ch == 0 || !utf8.valid_rune(k.ch) ? ' ' : k.ch
				strings.write_rune(&text, r)
			}
			j += 1
		}
		strings.write_string(sb, `{"t":`)
		json_write_str(sb, strings.to_string(text))
		strings.write_string(sb, `,"fg":`)
		write_color(sb, c.fg)
		strings.write_string(sb, `,"bg":`)
		write_color(sb, c.bg)
		fmt.sbprintf(sb, `,"a":%d}}`, c.a)
		i = j
	}
	strings.write_string(sb, end > 0 && cells[end - 1].wrap ? `],"wrapped":true}` : `],"wrapped":false}`)
}

@(private = "file")
write_cursor :: proc(sb: ^strings.Builder, g: ^Phone_Grid) {
	shape := "block"
	#partial switch g.cshape {
	case .Underline: shape = "underline"
	case .Bar:       shape = "bar"
	}
	fmt.sbprintf(sb, `"cursor":{{"x":%d,"y":%d,"visible":%v,"shape":"%s"},"modes":{{"altScreen":%v,"appCursor":%v,"bracketedPaste":%v,"mouse":%v}`,
		g.cx, g.cy, g.cvis, shape, g.alt, g.app_cursor, g.paste, g.mouse)
}

PHONE_PALETTE :: `{"fg":"#e6e6e6","bg":"#121318","ansi":["#000000","#cd3131","#0dbc79","#e5e510","#2472c8","#bc3fbc","#11a8cd","#e5e5e5","#666666","#f14c4c","#23d18b","#f5f543","#3b8eea","#d670d6","#29b8db","#ffffff"]}`

phone_snapshot_json :: proc(sb: ^strings.Builder, g: ^Phone_Grid, history: int) {
	fmt.sbprintf(sb, `{{"cols":%d,"rows":%d,"seq":%d,"historySize":%d,`, g.cols, g.rows, phone_next_seq(), history)
	write_cursor(sb, g)
	strings.write_string(sb, `,"palette":` + PHONE_PALETTE + `,"lines":[`)
	for r in 0 ..< g.rows {
		if r > 0 do strings.write_byte(sb, ',')
		phone_line_json(sb, g.cells[r * g.cols:(r + 1) * g.cols])
	}
	strings.write_string(sb, "]}")
}

// The frames that take the phone from `prev` to `g`; nothing when they look the same.
phone_frames :: proc(sb: ^strings.Builder, prev, g: ^Phone_Grid) {
	data := strings.builder_make(0, 8192, context.temp_allocator)
	if prev.cols != g.cols || prev.rows != g.rows || prev.gen != g.gen || g.history < prev.history {
		if prev.cols > 0 && prev.cols == g.cols && g.history >= prev.history {
			// History the phone has cached is no longer true. It drops its cache when the history
			// shrinks, so shrink it first.
			phone_snapshot_json(&data, g, 0)
			phone_sse_frame(sb, "snapshot", strings.to_string(data))
			strings.builder_reset(&data)
		}
		phone_snapshot_json(&data, g, g.history)
		phone_sse_frame(sb, "snapshot", strings.to_string(data))
		return
	}
	lines := strings.builder_make(0, 8192, context.temp_allocator)
	n := 0
	for r in 0 ..< g.rows {
		a, b := prev.cells[r * g.cols:(r + 1) * g.cols], g.cells[r * g.cols:(r + 1) * g.cols]
		if runtime.memory_equal(raw_data(a), raw_data(b), len(a) * size_of(Phone_Cell)) do continue
		if n > 0 do strings.write_byte(&lines, ',')
		n += 1
		fmt.sbprintf(&lines, `"%d":`, r)
		phone_line_json(&lines, b)
	}
	same := prev.cx == g.cx && prev.cy == g.cy && prev.cvis == g.cvis && prev.cshape == g.cshape && prev.history == g.history &&
		prev.app_cursor == g.app_cursor && prev.paste == g.paste && prev.mouse == g.mouse && prev.alt == g.alt
	if n == 0 && same do return
	fmt.sbprintf(&data, `{{"seq":%d,"lines":{{%s},`, phone_next_seq(), strings.to_string(lines))
	write_cursor(&data, g)
	fmt.sbprintf(&data, `,"historySize":%d}`, g.history)
	phone_sse_frame(sb, "diff", strings.to_string(data))
}

phone_history_json :: proc(sb: ^strings.Builder, h: ^Phone_History) {
	strings.write_string(sb, `{"lines":[`)
	lo := 0
	for e, i in h.ends {
		if i > 0 do strings.write_byte(sb, ',')
		phone_line_json(sb, h.cells[lo:e])
		lo = e
	}
	fmt.sbprintf(sb, `],"start":%d,"historySize":%d}`, h.start, h.size)
}

phone_grid_text :: proc(g: ^Phone_Grid) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for r in 0 ..< g.rows {
		row := g.cells[r * g.cols:(r + 1) * g.cols]
		end := len(row)
		for end > 0 && row[end - 1].ch == 0 && !row[end - 1].cont do end -= 1
		for c in row[:end] do if !c.cont do strings.write_rune(&sb, c.ch == 0 ? ' ' : c.ch)
		if r + 1 < g.rows do strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

// ── Streaming ────────────────────────────────────────────────────────────────

// Something that can be drawn as a terminal: a terminal, or a chat (phone_chat.odin).
Phone_Source :: struct {
	kind:     Phone_Sub_Kind,
	id:       string,
	frame_ms: int,
	capture:  proc(src: ^Phone_Source, g: ^Phone_Grid, first: bool) -> bool,
	chat:     ^Phone_Chat_State,
}

phone_term_capture :: proc(src: ^Phone_Source, g: ^Phone_Grid, first: bool) -> bool {
	q := Phone_Term_Req{id = src.id, grid = g, start = first}
	if !phone_term_do(&q) || !q.found do return false
	if len(q.why) > 0 do phone_grid_say(g, q.why) // the screen is where the person is looking
	return true
}

// A screen with nothing but a sentence on it, wrapped for a phone.
phone_grid_say :: proc(g: ^Phone_Grid, text: string) {
	g.cols, g.rows, g.history, g.cvis = 46, 24, 0, false
	clear(&g.cells)
	resize(&g.cells, g.cols * g.rows)
	x, y := 1, 1
	rest := text
	for w in strings.split_iterator(&rest, " ") {
		n := utf8.rune_count_in_string(w)
		if x > 1 && x + n > g.cols - 1 do x, y = 1, y + 1
		for r in w {
			if x < g.cols && y < g.rows do g.cells[y * g.cols + x].ch = r
			x += 1
		}
		x += 1
	}
}

// Serves one stream until the phone leaves, the session ends or the service stops.
phone_stream :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, src: ^Phone_Source) {
	gen := sync.atomic_load(&g_phone.auth_gen)
	sub: Phone_Sub
	if !phone_sub_open(&sub, src.kind, src.id) {
		phone_error(res, 503, "too many open connections")
		return
	}
	defer phone_sub_close(&sub)
	pages := false
	if v, has := phone_query(r, "pages"); has && v == "1" && src.kind == .Term {
		pages = true
		phone_sub_takes_pages(&sub)
	}
	grids: [2]Phone_Grid
	defer for &g in grids do phone_grid_destroy(&g)
	cur := 0
	if !src.capture(src, &grids[0], true) {
		phone_error(res, 404, "no such session")
		return
	}
	if !phone_stream_begin(c, res) do return
	sb := strings.builder_make(0, 16 * 1024)
	defer strings.builder_destroy(&sb)
	blank: Phone_Grid
	prev := &blank
	last: i64
	opened: i64 // the last page sent (phone_login.odin)
	for {
		g := &grids[cur]
		strings.builder_reset(&sb)
		phone_frames(&sb, prev, g)
		if pages do phone_login_frames(&sb, src.id, &opened)
		if g.exited do phone_sse_frame(&sb, "exit", fmt.tprintf(`{{"code":%d}`, g.exit_code))
		if strings.builder_len(sb) > 0 && !phone_send_all(c.fd, strings.to_string(sb)) do return
		if g.exited do return
		last = dterm_now_ms()
		prev = g
		cur ~= 1
		hold := g.hold
		free_all(context.temp_allocator)
		for {
			w := phone_stream_wait(c, &sub, r, &gen, hold ? 50 : PHONE_BEAT_MS)
			if w == .Gone do return
			if w == .News || hold do break
		}
		if since := int(dterm_now_ms() - last); since < src.frame_ms do diri_sleep_ms(i32(src.frame_ms - since))
		_ = sync.atomic_exchange(&sub.dirty, false)
		phone_drain_fd(sub.r)
		if !src.capture(src, &grids[cur], false) {
			_ = phone_send_all(c.fd, "event: exit\ndata: {\"code\":0}\n\n")
			return
		}
	}
}

// ── Terminals on hosts ───────────────────────────────────────────────────────
// A session on a host belongs to the host's helper; the Mac app attaches to it when its tab is
// shown. While a phone looks at one, the daemon attaches instead, over its own ssh. A helper has
// one viewer, so the Mac's pane pauses meanwhile and comes back after the phone leaves.

PHONE_REMOTE_KEEP_MS :: 5_000
PHONE_NO_HELPER :: "Diri on your Mac is missing the files it needs to reach other machines. Reinstall Diri on your Mac."

Phone_Remote :: struct {
	sid, host: string,
	cn:        ^Remote_Conn,
	fd:        i32,
	ts:        ^Term_Session,
	mu:        sync.Mutex, // ts and the flags below
	tin:       [dynamic]u8,
	wake_r, wake_w: i32,
	used_ms:   i64,
	users:     int,
	exited:    bool,
	exit_code: int,
	sync_ms:   i64,
	stop:      bool,
	fed:       bool, // the host has sent its screen
}

@(private = "file")
g_remotes: [dynamic]^Phone_Remote
@(private = "file")
g_remotes_mu: sync.Mutex

// Opens (or finds) the attach. The host comes from the app's list, never from the phone.
@(private = "file")
remote_open :: proc(sid: string, start: bool) -> ^Phone_Remote {
	sync.mutex_guard(&g_remotes_mu)
	for i := len(g_remotes) - 1; i >= 0; i -= 1 {
		rt := g_remotes[i]
		if rt.sid != sid do continue
		sync.mutex_guard(&rt.mu)
		if rt.stop do return nil // closing: the phone's next try opens it again
		rt.users += 1
		return rt
	}
	rec, ok := phone_remote_record(sid)
	if !ok do return nil
	sv: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &sv) != .OK do return nil
	remote_fd_flags(sv[0], true)
	remote_fd_flags(sv[1], true)
	g_remote_headless = true
	rt := new(Phone_Remote)
	rt.sid, rt.host = strings.clone(sid), strings.clone(rec.host)
	rt.fd = i32(sv[0])
	rt.ts = term_session_create(120, 32)
	rt.ts.headless = true
	rt.ts.remote = true
	rt.ts.pid = -1
	rt.ts.master_fd = rt.fd // answers to the program's questions go back the same way
	rt.ts.agent_kind = rec.agent
	p: [2]posix.FD
	_ = posix.pipe(&p)
	remote_fd_flags(p[0], true)
	remote_fd_flags(p[1], true)
	rt.wake_r, rt.wake_w = i32(p[0]), i32(p[1])
	rt.users = 1
	rt.cn = remote_conn_start(rec.host, lazy = true)
	if rt.cn == nil {
		posix.close(sv[1])
		remote_free(rt)
		return nil
	}
	if start do d1_remote_start(rt.cn, &rec) // diri1_remote.odin: one from Diri 1.0 starts when it is opened
	remote_conn_push(rt.cn, Remote_Cmd{kind = .Attach, sid = strings.clone(sid), mux_fd = sv[1], cols = 120, rows = 32})
	remote_conn_kick(rt.cn)
	append(&g_remotes, rt)
	thread.create_and_start_with_poly_data(rt, remote_thread, self_cleanup = true)
	return rt
}

@(private = "file")
remote_free :: proc(rt: ^Phone_Remote) {
	diri_fd_close(rt.fd)
	diri_fd_close(rt.wake_r)
	diri_fd_close(rt.wake_w)
	if rt.cn != nil do remote_conn_stop(rt.cn)
	rt.ts.master_fd = -1
	term_session_destroy(rt.ts)
	delete(rt.sid)
	delete(rt.host)
	delete(rt.tin)
	free(rt)
}

@(private = "file")
remote_release :: proc(rt: ^Phone_Remote) {
	sync.mutex_lock(&rt.mu)
	rt.users -= 1
	rt.used_ms = dterm_now_ms()
	sync.mutex_unlock(&rt.mu)
	phone_wake_fd(rt.wake_w)
}

// Reads the session's output into its own screen. Ends itself when no phone has used it for a
// moment, and then tells the app the session is free.
@(private = "file")
remote_thread :: proc(rt: ^Phone_Remote) {
	context = runtime.default_context()
	buf := make([]u8, 32 * 1024)
	defer delete(buf)
	opened := dterm_now_ms()
	for {
		free_all(context.temp_allocator)
		timeout: i32 = -1
		sync.mutex_lock(&rt.mu)
		if rt.users == 0 && !phone_remote_watched(rt.sid) { // a closing stream wakes this thread (phone_sub_close)
			left := rt.used_ms + PHONE_REMOTE_KEEP_MS - dterm_now_ms()
			if left <= 0 do rt.stop = true
			timeout = i32(max(left, 0))
		}
		stop := rt.stop || sync.atomic_load(&g_phone.stopping)
		out := len(rt.tin) > 0
		sync.mutex_unlock(&rt.mu)
		if stop do break
		pfds := [2]posix.pollfd{{fd = posix.FD(rt.exited ? -1 : rt.fd), events = out ? {.IN, .OUT} : {.IN}}, {fd = posix.FD(rt.wake_r), events = {.IN}}}
		_ = posix.poll(&pfds[0], 2, timeout)
		if pfds[1].revents != {} do phone_drain_fd(rt.wake_r)
		if rt.exited do continue
		got := false
		sync.mutex_lock(&rt.mu)
		for len(rt.tin) > 0 {
			w := posix.write(posix.FD(rt.fd), raw_data(rt.tin), uint(len(rt.tin)))
			if w <= 0 do break
			remove_range(&rt.tin, 0, int(w))
		}
		for total := 0; total < DTERM_READ_BUDGET; {
			n := diri_fd_read_nonblock(rt.fd, &buf[0], i32(len(buf)))
			if n > 0 {
				term_feed(rt.ts, buf[:n], 0)
				rt.fed = true
				total += int(n)
				got = true
				continue
			}
			if n < 0 {
				rt.exited = true
				got = true
				sync.mutex_lock(&rt.cn.mu)
				for e in rt.cn.exits do if e.sid == rt.sid do rt.exit_code = int(e.code)
				sync.mutex_unlock(&rt.cn.mu)
			}
			break
		}
		sync.mutex_unlock(&rt.mu)
		if got do phone_notify(.Term, strings.concatenate({REMOTE_ID_PREFIX, rt.sid}, context.temp_allocator))
	}
	sync.mutex_lock(&g_remotes_mu)
	for x, i in g_remotes do if x == rt {
		unordered_remove(&g_remotes, i)
		break
	}
	sync.mutex_unlock(&g_remotes_mu)
	remote_conn_stop(rt.cn)
	rt.cn = nil
	// The app re-attaches when it hears from the host, at the earliest 10 s after it lost the session.
	for dterm_now_ms() - opened < 11_000 && !sync.atomic_load(&g_phone.stopping) do diri_sleep_ms(200)
	_ = phone_on_main(&rt.host, proc(d: ^Daemon, host: ^string) {
		phone_tell_app(d, "host_free", "host", host^)
	})
	remote_free(rt)
}

// Wakes the remote sessions to look at who still uses them.
phone_remote_poke :: proc() {
	sync.mutex_guard(&g_remotes_mu)
	for rt in g_remotes do phone_wake_fd(rt.wake_w)
}

phone_remotes_look :: proc() {
	sync.mutex_guard(&g_remotes_mu)
	for rt in g_remotes do remote_conn_look(rt.cn)
}

phone_remote_watched :: proc(sid: string) -> bool {
	id := strings.concatenate({REMOTE_ID_PREFIX, sid}, context.temp_allocator)
	sync.mutex_guard(&g_phone.subs_mu)
	for s in g_phone.subs do if s.kind == .Term && s.id == id do return true
	return false
}

phone_remote_stop_all :: proc() {
	for {
		sync.mutex_lock(&g_remotes_mu)
		n := len(g_remotes)
		for rt in g_remotes do phone_wake_fd(rt.wake_w)
		sync.mutex_unlock(&g_remotes_mu)
		if n == 0 do break
		diri_sleep_ms(5)
	}
	delete(g_remotes)
	g_remotes = nil
}

phone_remote_do :: proc(q: ^Phone_Term_Req) -> bool {
	sid := q.id[len(REMOTE_ID_PREFIX):]
	if len(remote_load_artifacts()) == 0 { // nothing can reach a host without them
		_, q.found = phone_remote_record(sid)
		q.why, q.far = PHONE_NO_HELPER, true
		return true
	}
	rt := remote_open(sid, !q.end_it)
	if rt == nil do return true // not found
	defer remote_release(rt)
	q.found, q.ok = true, true
	if q.grid != nil || q.history != nil { // just attached: its screen is on the way
		for _ in 0 ..< 60 {
			sync.mutex_lock(&rt.mu)
			ready := rt.fed || rt.exited
			sync.mutex_unlock(&rt.mu)
			if !ready && remote_conn_state(rt.cn) == .Offline do break // gave up for now
			if ready || sync.atomic_load(&g_phone.stopping) do break
			diri_sleep_ms(50)
		}
	}
	sync.mutex_lock(&rt.mu)
	defer sync.mutex_unlock(&rt.mu)
	ts := rt.ts
	q.ended, q.paste = rt.exited, ts.bracketed_paste
	if q.wheel != 0 do q.bytes = phone_wheel_bytes(ts, q.wheel, q.col, q.row)
	if len(q.bytes) > 0 {
		if rt.exited do q.ok = false
		else {
			append(&rt.tin, ..q.bytes)
			phone_ledger_add(q.key)
			phone_wake_fd(rt.wake_w)
		}
	}
	if q.refit do q.cols, q.rows = 120, 32 // the Mac takes its own size again when it re-attaches
	if q.cols > 0 {
		ts.headless_resize = true
		term_session_resize(ts, q.cols, q.rows)
		ts.headless_resize = false
		remote_conn_push(rt.cn, Remote_Cmd{kind = .Resize, sid = strings.clone(rt.sid), cols = u16(q.cols), rows = u16(q.rows)})
		phone_notify(.Term, q.id)
	}
	if q.end_it do remote_conn_push(rt.cn, Remote_Cmd{kind = .Kill, sid = strings.clone(rt.sid)})
	if q.grid != nil {
		now := dterm_now_ms()
		if !ts.sync_output do rt.sync_ms = 0
		else if rt.sync_ms == 0 do rt.sync_ms = now
		phone_grid_capture(ts, q.grid, rt.sync_ms > 0 ? now - rt.sync_ms : 0)
		q.grid.exited, q.grid.exit_code = rt.exited, rt.exit_code
	}
	if q.history != nil do phone_history_copy(ts, q.history)
	q.size_c, q.size_r = ts.primary.cols, ts.primary.rows
	return true
}

