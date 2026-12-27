package diri

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// ── Find in a chat or terminal: ⌘F ───────────────────────────────────────────
//
// ⌘F opens a small bar over the top right of the focused chat or terminal. What is typed is
// searched case-insensitively through everything the view holds: every message of the chat (also
// those above the part laid out so far, chat_open.odin), or the terminal's history and screen.
// Return / ⌘G go to the next match and ⇧Return / ⇧⌘G to the previous one, wrapping at the ends; the
// view scrolls to the current match. Escape closes the bar and its highlights. A web page keeps
// its own ⌘F (diri_key_equivalent_route sends it to a focused page; a browser tab is never a
// target here), and ⌘K search is unchanged.
//
// Chat: matches are counted in each message's text as it reads on screen (find_plain_md: the
// Markdown without its markup), so "3 of 12" counts what can be seen. Highlights come from the
// runs the renderer recorded this frame (Words_Interact): a message's runs, joined, are searched
// again and the n-th hit there is the n-th match of the message. Long replies are drawn in pieces
// (words_segments.odin); each drawn piece is marked with where it starts in the text, so a match in
// a later piece keeps its number when the pieces above it are not drawn.
//
// Terminal: rows of history and screen are searched cell by cell; draw_terminal_pane paints the
// matched cells (chat_find_term_row) and the scroll offset moves to the current one.

ID_CHAT_FIND :: Widget_Id(191)

@(private = "file")
FIND_QUERY_CAP :: 255
@(private = "file")
FIND_REVEAL_FRAMES :: 8 // frames allowed to bring the current match into view (layout settles)
@(private = "file")
FIND_TERM_RESCAN_S :: 0.12 // a terminal printing output is searched again at most this often
FIND_TERM_ROW_MAX :: 512 // columns a terminal row's highlight mask covers

Find_Kind :: enum u8 {
	None,
	Chat,
	Term,
}

// One match in a chat: the message, its number in that message, and where it starts in the
// message's plain text.
Find_Match :: struct {
	msg: i32,
	ord: i32,
	off: i32,
}

// One match in a terminal: an absolute row (term_window_to_abs_row) and columns [c0, c1).
Find_Term_Match :: struct {
	row:    i64,
	c0, c1: i32,
}

// A piece of a hit inside one recorded run: bytes [b0, b1) of runs[run].text, hit number `ord`.
Find_Piece :: struct {
	run:    int,
	b0, b1: int,
	ord:    int,
}

@(private = "file")
Find_Msg :: struct {
	ptr:   rawptr, // the message text this was made from (texts are replaced, not edited)
	n:     int,
	user:  bool,
	valid: bool,
	plain: string,
	offs:  [dynamic]i32, // match starts in plain
}

@(private = "file")
Find_Group :: struct {
	msg:            int,
	run_lo, run_hi: int,
	seg_lo, seg_hi: int,
}

@(private = "file")
Find_Prefix :: struct {
	msg, pos, count: int,
}

@(private = "file")
FIND_PIECE_CACHE_SLOTS :: 128

@(private = "file")
Find_Piece_Cached :: struct {
	run:      int,
	b0, b1:   int,
	ord_rel:  int,
	w0, w1:   f32,
	has_text: bool,
}

@(private = "file")
Find_Piece_Cache_Entry :: struct {
	valid:     bool,
	msg:       int,
	seg_pos:   int,
	run_count: int,
	q_serial:  u64,
	runs_fp:   u64,
	pieces:    [dynamic]Find_Piece_Cached,
}

Chat_Find :: struct {
	open:       bool,
	kind:       Find_Kind,
	id_buf:     [64]u8,
	id_len:     int,
	term:       ^Term_Session, // identity only: compared, never read unless it is the agent's terminal
	field:      Text_Field,
	store:      [FIND_QUERY_CAP]u8,
	serial:     i64,
	back_focus: Widget_Id,
	// The query the matches were made for, folded to lower case.
	q:          [FIND_QUERY_CAP]u8,
	q_len:      int,
	q_serial:   u64,
	qr:         [dynamic]rune,
	built:      bool,
	pick:       bool, // choose the current match near the view on the next build
	cur:        int,  // index into matches / tmatches, -1 = none
	reveal:     int,  // frames left to bring `cur` into view
	// Chat
	msgs:        [dynamic]Find_Msg,
	matches:     [dynamic]Find_Match,
	prefix:      [dynamic]Find_Prefix,
	groups:      [dynamic]Find_Group, // this frame's drawn messages
	msg_y:       [dynamic]f32,        // this frame's message tops, document space (-1 unknown)
	piece_cache:  [FIND_PIECE_CACHE_SLOTS]Find_Piece_Cache_Entry,
	piece_evict:  u32,
	frame_on:     bool,
	view_lo:     int, // messages in view last frame
	view_hi:     int,
	// Terminal
	tmatches:     [dynamic]Find_Term_Match,
	t_sb_matches: [dynamic]Find_Term_Match, // cached matches for scrollback rows [0 ..< t_sb_scanned)
	t_sb_scanned: int,
	t_sb_first:   rawptr,
	t_sb_last:    rawptr,
	t_seq:        u64,
	t_gen:        u32,
	t_sb:         int,
	t_alt:        bool,
	t_rows:       int,
	t_cols:       int,
	t_scan_at:    f64,
	t_pending:    bool,
	// Bar, as last drawn
	bar_r:      Rect,
	field_r:    Rect,
	prev_r:     Rect,
	next_r:     Rect,
	close_r:    Rect,
	text_x:     f32,
	drag:       bool,
	seen:       bool,
	missed:     int,
	ime:        [4]f32,
}

g_find: Chat_Find

chat_find_is_open :: proc() -> bool {
	return g_find.open
}

chat_find_focused :: proc(app: ^App_State) -> bool {
	return g_find.open && app.beh.focused_id == ID_CHAT_FIND
}

chat_find_query :: proc() -> string {
	return field_str(&g_find.field)
}

// Matches found, and the current one (1-based, 0 = none).
chat_find_count :: proc() -> (cur, total: int) {
	s := &g_find
	total = s.kind == .Term ? len(s.tmatches) : len(s.matches)
	if s.cur >= 0 && s.cur < total do cur = s.cur + 1
	return
}

// ── Matching ─────────────────────────────────────────────────────────────────

@(private = "file")
find_fold :: #force_inline proc(r: rune) -> rune {
	if r < 0x80 {
		if r >= 'A' && r <= 'Z' do return r + 32
		return r
	}
	return unicode.to_lower(r)
}

// `q` folded to lower case, one rune each.
find_fold_query :: proc(q: string, out: ^[dynamic]rune) {
	clear(out)
	for r in q do append(out, find_fold(r))
}

@(private = "file")
find_ascii_lower :: #force_inline proc(b: u8) -> u8 {
	return (b >= 'A' && b <= 'Z') ? b + 32 : b
}

// Byte ranges of every case-insensitive occurrence of the folded query `qr` in `s`, in order and
// without overlap.
find_ranges :: proc(s: string, qr: []rune, out: ^[dynamic][2]int) {
	qn := len(qr)
	if qn == 0 || len(s) == 0 do return

	// ASCII query fast path: skips utf8.decode_rune_in_string on ASCII bytes while still decoding
	// any non-ASCII byte in `s` so Unicode folds (e.g. U+212A 'K' -> 'k', U+0130 'İ' -> 'i') match.
	if qn <= 256 {
		qb: [256]u8 = ---
		all_ascii := true
		for r, idx in qr {
			if r >= 0x80 {
				all_ascii = false
				break
			}
			qb[idx] = u8(r)
		}
		if all_ascii {
			q0 := qb[0]
			q0_alpha := q0 >= 'a' && q0 <= 'z'
			n := len(s)
			i := 0
			for i < n {
				if q0_alpha {
					for i < n {
						b := s[i]
						if b < 0x80 {
							if (b | 0x20) == q0 do break
							i += 1
						} else {
							break
						}
					}
				} else {
					for i < n {
						b := s[i]
						if b < 0x80 {
							if b == q0 do break
							i += 1
						} else {
							break
						}
					}
				}
				if i >= n do return
				j, k := i, 0
				if s[i] < 0x80 {
					j = i + 1
					k = 1
				}
				for k < qn && j < n {
					bj := s[j]
					if bj < 0x80 {
						if find_ascii_lower(bj) != qb[k] do break
						j += 1
						k += 1
					} else {
						r, sz := utf8.decode_rune_in_string(s[j:])
						if find_fold(r) != qr[k] do break
						j += sz
						k += 1
					}
				}
				if k == qn {
					append(out, [2]int{i, j})
					i = j
					continue
				}
				if s[i] < 0x80 {
					i += 1
				} else {
					_, sz := utf8.decode_rune_in_string(s[i:])
					i += max(sz, 1)
				}
			}
			return
		}
	}

	q0 := qr[0]
	i := 0
	for i < len(s) {
		b := s[i]
		if b < 0x80 {
			if q0 >= 0x80 || find_fold(rune(b)) != q0 {
				i += 1
				continue
			}
		}
		j, k := i, 0
		for k < qn && j < len(s) {
			r, n := utf8.decode_rune_in_string(s[j:])
			if find_fold(r) != qr[k] do break
			j += n
			k += 1
		}
		if k == qn {
			append(out, [2]int{i, j})
			i = j
			continue
		}
		if b < 0x80 {
			i += 1
		} else {
			_, n := utf8.decode_rune_in_string(s[i:])
			i += max(n, 1)
		}
	}
}

find_count :: proc(s: string, qr: []rune) -> int {
	hits := make([dynamic][2]int, 0, 8, context.temp_allocator)
	find_ranges(s, qr, &hits)
	return len(hits)
}

// The text of a reply as it reads on screen: block by block, without Markdown markup or link
// targets, one line between blocks.
find_plain_md :: proc(src: string, allocator := context.temp_allocator) -> string {
	if len(src) == 0 do return ""
	doc := words_parse(src, false, context.temp_allocator)
	sb := strings.builder_make(0, len(src), allocator)
	spans :: proc(sb: ^strings.Builder, sp: []Words_Span) {
		for s in sp do strings.write_string(sb, s.text)
	}
	for &blk in doc.blocks {
		start := strings.builder_len(sb)
		switch blk.kind {
		case .Paragraph, .Heading, .Blockquote, .List_Item, .Footnote_Def:
			spans(&sb, doc.spans[blk.span_start:blk.span_start + blk.span_count])
		case .Code_Fence:
			for l, i in doc.code_lines[blk.line_start:blk.line_start + blk.line_count] {
				if i > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, l)
			}
		case .Table:
			for ci in 0 ..< blk.table_cols * blk.table_rows {
				k := blk.cell_start + ci
				if k >= len(doc.table_cell_spans) do break
				if ci > 0 do strings.write_byte(&sb, '\n')
				r := doc.table_cell_spans[k]
				spans(&sb, doc.spans[r.start:r.start + r.count])
			}
		case .Visual:
			vd := visual_parse_lines(doc.code_lines[blk.line_start:blk.line_start + blk.line_count], blk.fence_open, context.temp_allocator)
			if len(vd.title) > 0 do strings.write_string(&sb, vd.title)
		case .Mermaid:
			for l, i in doc.code_lines[blk.line_start:blk.line_start + blk.line_count] {
				if i > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, l)
			}
		case .Details:
			if len(blk.lang) > 0 do strings.write_string(&sb, blk.lang)
			if len(blk.url) > 0 {
				if len(blk.lang) > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, find_plain_md(blk.url))
			}
		case .Math_Block, .Image, .Thematic_Break:
		}
		if strings.builder_len(sb) > start do strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

// A sent message as it reads in its bubble: quoted replies, then what was typed.
find_plain_user :: proc(text: string, allocator := context.temp_allocator) -> string {
	if user_bubble_quotes(text) != 0 || (len(text) > 0 && text[0] == '>') {
		qs, body := prompt_split_quotes(text)
		body = strings.trim_left(body, " \t\r\n")
		rest := ""
		if text[0] == '>' do body, rest = uq_part(body)
		sb := strings.builder_make(allocator)
		for q in qs do strings.write_string(&sb, find_plain_md(q))
		if user_bubble_quotes(body) != 0 {
			for p in uq_parts(body) {
				strings.write_string(&sb, p.n > 0 ? find_plain_md(p.text) : text_lf(p.text))
				if p.n == 0 do strings.write_byte(&sb, '\n')
			}
		} else {
			strings.write_string(&sb, text_lf(body))
			if len(rest) > 0 do strings.write_byte(&sb, '\n')
		}
		if len(rest) > 0 do strings.write_string(&sb, find_plain_user(rest, context.temp_allocator))
		return strings.to_string(sb)
	}
	return strings.clone(text_lf(text), allocator)
}

// Joins recorded runs the way they read: runs on one line follow each other; a run that starts a
// new line, or sits apart on its line (a table cell), comes after a line break unless the run
// before it ended in a space (a wrapped paragraph) or it carries on a wrapped code line. Hits of
// `qr` in the joined text come back as pieces per run, numbered from `ord0`.
find_pieces :: proc(runs: []Words_Text_Run, qr: []rune, ord0: int, out: ^[dynamic]Find_Piece) -> (hits: int) {
	if len(runs) == 0 || len(qr) == 0 do return 0
	sb := strings.builder_make(context.temp_allocator)
	starts := make([]int, len(runs), context.temp_allocator)
	for &r, i in runs {
		if i > 0 {
			p := runs[i - 1]
			new_line := abs(r.y_doc - p.y_doc) > 1.0 || r.r.x < p.r.x - 0.5
			apart := !new_line && r.r.x > p.r.x + p.r.w + 8.0
			ends_ws := len(p.text) > 0 && (p.text[len(p.text) - 1] == ' ' || p.text[len(p.text) - 1] == '\t')
			if (new_line && !ends_ws && !r.cont) || apart do strings.write_byte(&sb, '\n')
		}
		starts[i] = strings.builder_len(sb)
		strings.write_string(&sb, r.text)
	}
	joined := strings.to_string(sb)
	ranges := make([dynamic][2]int, 0, 8, context.temp_allocator)
	find_ranges(joined, qr, &ranges)
	ri := 0
	for h, hi in ranges {
		for ri < len(runs) && starts[ri] + len(runs[ri].text) <= h[0] do ri += 1
		for k := ri; k < len(runs) && starts[k] < h[1]; k += 1 {
			s, e := starts[k], starts[k] + len(runs[k].text)
			b0, b1 := max(h[0], s) - s, min(h[1], e) - s
			if b1 > b0 do append(out, Find_Piece{run = k, b0 = b0, b1 = b1, ord = ord0 + hi})
		}
	}
	return len(ranges)
}

// Next / previous with wrap-around.
find_step :: proc(cur, total, dir: int) -> int {
	if total <= 0 do return -1
	if cur < 0 || cur >= total do return dir >= 0 ? 0 : total - 1
	return (cur + dir + total) % total
}

// ── Opening and closing ──────────────────────────────────────────────────────

// What ⌘F would search in the active view: a chat or a terminal; nothing for web pages, notes,
// changes and pages that cover the session.
@(private = "file")
find_target :: proc(app: ^App_State) -> (kind: Find_Kind, ts: ^Term_Session) {
	i := app.active_agent
	if i < 0 || i >= app.agent_count || app.beh.overlay_count > 0 || app.onboarding.active do return .None, nil
	if sched_page_active(app) || agents_page_active(app) do return .None, nil
	a := &app.agents[i]
	switch row_kind(a) {
	case .Chat:
		if app_store_thread_for_agent(app, i) != nil do return .Chat, nil
	case .Terminal:
		if t := app_term_for_agent(app, i); t != nil do return .Term, t
	case .Browser, .Phone, .Note, .Diff, .Plugin: // their own find, or none
	}
	return .None, nil
}

chat_find_open :: proc(app: ^App_State) -> bool {
	kind, ts := find_target(app)
	if kind == .None do return false
	s := &g_find
	id := agent_id(&app.agents[app.active_agent])
	if len(id) == 0 || len(id) > len(s.id_buf) do return false
	if s.open && (s.kind != kind || string(s.id_buf[:s.id_len]) != id || s.term != ts) do chat_find_close(app)
	if !s.open {
		s.open = true
		s.kind = kind
		s.term = ts
		s.id_len = copy(s.id_buf[:], id)
		s.built = false
		s.pick = true
		s.cur = -1
		s.missed = 0
		s.serial += 1
		s.field.ext = s.store[:]
		s.back_focus = app.beh.focused_id
	} else if app.beh.focused_id != ID_CHAT_FIND {
		s.back_focus = app.beh.focused_id
	}
	_, _ = edit_field_apply(&s.field, .Select_All, false, nil, 0)
	field_history_sync(field_history_for(&s.field, s.serial), app.elapsed_sec)
	app.beh.focused_id = ID_CHAT_FIND
	return true
}

chat_find_close :: proc(app: ^App_State) {
	s := &g_find
	if !s.open do return
	if app != nil && app.beh.focused_id == ID_CHAT_FIND do app.beh.focused_id = s.back_focus
	s.open = false
	s.kind = .None
	s.term = nil
	s.drag = false
	s.cur = -1
	s.reveal = 0
	s.q_len = 0
	find_free_matches()
}

@(private = "file")
find_free_matches :: proc() {
	s := &g_find
	for &m in s.msgs {
		delete(m.plain)
		delete(m.offs)
	}
	for &e in s.piece_cache {
		delete(e.pieces)
		e = {}
	}
	delete(s.msgs)
	delete(s.matches)
	delete(s.prefix)
	delete(s.groups)
	delete(s.msg_y)
	delete(s.tmatches)
	delete(s.t_sb_matches)
	delete(s.qr)
	s.msgs, s.matches, s.prefix, s.groups, s.msg_y, s.tmatches, s.t_sb_matches, s.qr = {}, {}, {}, {}, {}, {}, {}, {}
	s.t_sb_scanned = 0
	s.t_sb_first = nil
	s.t_sb_last = nil
	s.q_serial += 1
	s.built = false
}

// Next (+1) or previous (-1) match, and bring it into view.
chat_find_go :: proc(app: ^App_State, dir: int) {
	s := &g_find
	if !s.open do return
	find_sync(app)
	_, total := chat_find_count()
	s.cur = find_step(s.cur, total, dir)
	s.reveal = s.cur >= 0 ? FIND_REVEAL_FRAMES : 0
}

// ── Keeping the matches current ──────────────────────────────────────────────

// Brings the match list up to date with the query and the content. True when another frame is
// needed (a terminal that is printing is searched again shortly).
@(private = "file")
find_sync :: proc(app: ^App_State) -> (again: bool) {
	s := &g_find
	if !s.open do return false
	idx := find_agent_idx_by_id(app, string(s.id_buf[:s.id_len]))
	if idx < 0 {
		chat_find_close(app)
		return false
	}
	switch s.kind {
	case .Chat:
		if live := app_store_thread_for_agent(app, idx); live != nil do find_chat_sync(live)
	case .Term:
		ts := app_term_for_agent(app, idx)
		if ts == nil || ts != s.term {
			chat_find_close(app)
			return false
		}
		return find_term_sync(ts, app.elapsed_sec)
	case .None:
	}
	return false
}

// True when the query changed since the matches were made (and takes the new one).
@(private = "file")
find_take_query :: proc() -> bool {
	s := &g_find
	q := field_str(&s.field)
	if s.built && q == string(s.q[:s.q_len]) do return false
	s.q_len = copy(s.q[:], q)
	find_fold_query(q, &s.qr)
	s.q_serial += 1
	s.pick = true
	return true
}

@(private = "file")
find_chat_sync :: proc(live: ^Store_Thread) {
	s := &g_find
	q_new := find_take_query()
	changed := q_new
	n := len(live.messages)
	for len(s.msgs) > n {
		m := pop(&s.msgs)
		delete(m.plain)
		delete(m.offs)
		changed = true
	}
	for len(s.msgs) < n do append(&s.msgs, Find_Msg{})
	hits := make([dynamic][2]int, 0, 16, context.temp_allocator)
	for &m, i in live.messages {
		fm := &s.msgs[i]
		same := fm.valid && fm.ptr == raw_data(m.text) && fm.n == len(m.text) && fm.user == m.from_user
		if same && !q_new do continue
		if !same {
			delete(fm.plain)
			fm.plain = m.from_user ? find_plain_user(m.att_refs >= ATT_REFS_V3 ? inline_quotes_to_runes(m.text) : m.text, context.allocator) : find_plain_md(m.text, context.allocator)
			fm.ptr, fm.n, fm.user, fm.valid = raw_data(m.text), len(m.text), m.from_user, true
		}
		clear(&fm.offs)
		clear(&hits)
		find_ranges(fm.plain, s.qr[:], &hits)
		for h in hits do append(&fm.offs, i32(h[0]))
		changed = true
	}
	if !changed && s.built do return
	prev := Find_Match{msg = -1}
	if s.cur >= 0 && s.cur < len(s.matches) do prev = s.matches[s.cur]
	clear(&s.matches)
	clear(&s.prefix)
	for &fm, i in s.msgs {
		for off, k in fm.offs do append(&s.matches, Find_Match{msg = i32(i), ord = i32(k), off = off})
	}
	s.built = true
	s.cur = -1
	if len(s.matches) == 0 do return
	if s.pick {
		s.pick = false
		s.cur = find_chat_pick()
		s.reveal = FIND_REVEAL_FRAMES
		return
	}
	if prev.msg < 0 do return
	for mt, i in s.matches {
		if mt.msg > prev.msg || (mt.msg == prev.msg && mt.ord >= prev.ord) {
			s.cur = i
			return
		}
	}
	s.cur = len(s.matches) - 1
}

// The first match in view, else the closest one above it, else the first.
@(private = "file")
find_chat_pick :: proc() -> int {
	s := &g_find
	above := -1
	for mt, i in s.matches {
		m := int(mt.msg)
		if m >= s.view_lo && m <= s.view_hi do return i
		if m < s.view_lo do above = i
	}
	return above >= 0 ? above : 0
}

@(private = "file")
find_cell_fold :: #force_inline proc(ch: rune) -> rune {
	if ch == 0 do return ' '
	if ch < 0x80 {
		if ch >= 'A' && ch <= 'Z' do return ch + 32
		return ch
	}
	return unicode.to_lower(ch)
}

@(private = "file")
find_term_scan_row :: proc(cells: []Term_Cell, row: i64, qr: []rune, out: ^[dynamic]Find_Term_Match) {
	qn := len(qr)
	cn := len(cells)
	if qn == 0 || cn < qn do return
	q0 := qr[0]
	q0_alpha := q0 >= 'a' && q0 <= 'z'
	q0_ascii_nonsp := q0 > 0 && q0 < 0x80 && !q0_alpha && q0 != ' '
	limit := cn - qn
	x := 0
	for x <= limit {
		c := cells[x]
		if q0_alpha {
			if c.ch < 0x80 {
				if (c.ch | 0x20) != q0 {
					x += 1
					continue
				}
			} else if unicode.to_lower(c.ch) != q0 {
				x += 1
				continue
			}
			if c.wide_cont {
				x += 1
				continue
			}
		} else if q0_ascii_nonsp {
			if c.ch < 0x80 {
				if c.ch != q0 {
					x += 1
					continue
				}
			} else if unicode.to_lower(c.ch) != q0 {
				x += 1
				continue
			}
			if c.wide_cont {
				x += 1
				continue
			}
		} else {
			if c.wide_cont || find_cell_fold(c.ch) != q0 {
				x += 1
				continue
			}
		}
		last_x := x
		cx := x + 1
		k := 1
		for k < qn && cx < cn {
			cc := cells[cx]
			if cc.wide_cont {
				cx += 1
				continue
			}
			if find_cell_fold(cc.ch) != qr[k] do break
			last_x = cx
			cx += 1
			k += 1
		}
		if k == qn {
			c1 := i32(last_x + (cells[last_x].wide_lead ? 2 : 1))
			append(out, Find_Term_Match{row = row, c0 = i32(x), c1 = c1})
			x = last_x + 1
			continue
		}
		x += 1
	}
}

@(private = "file")
find_term_sync :: proc(ts: ^Term_Session, now: f64) -> (again: bool) {
	s := &g_find
	sc := term_active_screen(ts)
	sb := ts.use_alt ? 0 : len(ts.sb_lines)
	q_new := find_take_query()
	moved := ts.content_seq != s.t_seq || ts.sb_gen != s.t_gen || sb != s.t_sb || ts.use_alt != s.t_alt || sc.rows != s.t_rows || sc.cols != s.t_cols
	if !q_new && !moved && s.built {
		s.t_pending = false
		return false
	}
	if !q_new && s.built && now - s.t_scan_at < FIND_TERM_RESCAN_S && now >= s.t_scan_at {
		s.t_pending = true
		return true
	}
	prev := Find_Term_Match{row = -1}
	if s.cur >= 0 && s.cur < len(s.tmatches) do prev = s.tmatches[s.cur]
	sb_reset := q_new || ts.use_alt || ts.sb_gen != s.t_gen || ts.use_alt != s.t_alt || sc.rows != s.t_rows || sc.cols != s.t_cols || sb < s.t_sb_scanned
	if !sb_reset && s.t_sb_scanned > 0 {
		if raw_data(ts.sb_lines[0]) != s.t_sb_first || raw_data(ts.sb_lines[s.t_sb_scanned - 1]) != s.t_sb_last {
			sb_reset = true
		}
	}
	if ts.sb_gen != s.t_gen || ts.use_alt != s.t_alt do prev.row = -1 // rows were renumbered
	s.t_seq, s.t_gen, s.t_sb, s.t_alt, s.t_rows, s.t_cols = ts.content_seq, ts.sb_gen, sb, ts.use_alt, sc.rows, sc.cols
	s.t_scan_at = now
	s.t_pending = false

	if sb_reset {
		clear(&s.t_sb_matches)
		s.t_sb_scanned = 0
		s.t_sb_first = nil
		s.t_sb_last = nil
	}
	if len(s.qr) == 0 {
		clear(&s.tmatches)
	} else {
		if !ts.use_alt {
			for row in s.t_sb_scanned ..< sb {
				find_term_scan_row(ts.sb_lines[row][:], i64(row), s.qr[:], &s.t_sb_matches)
			}
			s.t_sb_scanned = sb
			s.t_sb_first = sb > 0 ? raw_data(ts.sb_lines[0]) : nil
			s.t_sb_last = sb > 0 ? raw_data(ts.sb_lines[sb - 1]) : nil
			resize(&s.tmatches, len(s.t_sb_matches))
			if len(s.t_sb_matches) > 0 do copy(s.tmatches[:], s.t_sb_matches[:])
		} else {
			clear(&s.tmatches)
		}
		for y in 0 ..< sc.rows {
			if (y + 1) * sc.cols > len(sc.cells) do break
			find_term_scan_row(sc.cells[y * sc.cols:(y + 1) * sc.cols], i64(sb + y), s.qr[:], &s.tmatches)
		}
	}

	s.built = true
	s.cur = -1
	if len(s.tmatches) == 0 do return false
	if s.pick {
		s.pick = false
		s.cur = find_term_pick(ts)
		s.reveal = FIND_REVEAL_FRAMES
		return false
	}
	if prev.row < 0 do return false
	for mt, i in s.tmatches {
		if mt.row > prev.row || (mt.row == prev.row && mt.c0 >= prev.c0) {
			s.cur = i
			return false
		}
	}
	s.cur = len(s.tmatches) - 1
	return false
}

// Every match of `qr` in the terminal's history and screen, by row and column.
find_term_scan :: proc(ts: ^Term_Session, qr: []rune, out: ^[dynamic]Find_Term_Match) {
	clear(out)
	if len(qr) == 0 do return
	sc := term_active_screen(ts)
	sb := ts.use_alt ? 0 : len(ts.sb_lines)
	for row in 0 ..< sb {
		find_term_scan_row(ts.sb_lines[row][:], i64(row), qr, out)
	}
	for y in 0 ..< sc.rows {
		if (y + 1) * sc.cols > len(sc.cells) do break
		find_term_scan_row(sc.cells[y * sc.cols:(y + 1) * sc.cols], i64(sb + y), qr, out)
	}
}

@(private = "file")
find_term_pick :: proc(ts: ^Term_Session) -> int {
	s := &g_find
	top := term_window_to_abs_row(ts, 0)
	bot := top + i64(term_active_screen(ts).rows)
	above := -1
	for mt, i in s.tmatches {
		if mt.row >= top && mt.row < bot do return i
		if mt.row < top do above = i
	}
	return above >= 0 ? above : 0
}

// ── Events ───────────────────────────────────────────────────────────────────

// Before the app's own key handling. True when find used the event.
chat_find_event :: proc(app: ^App_State, ev: Event) -> bool {
	s := &g_find
	if ev.kind == .Key_Down && (ev.mods & MOD_CMD) != 0 && (ev.mods & (MOD_CTRL | MOD_ALT)) == 0 {
		// ⌘F is chat.find in keybindings.odin, opened from app_frame, so it can be rebound.
		if ev.key == .G && s.open && app.beh.overlay_count == 0 {
			chat_find_go(app, (ev.mods & MOD_SHIFT) != 0 ? -1 : 1)
			return true
		}
	}
	if !s.open do return false
	focused := app.beh.focused_id == ID_CHAT_FIND
	f := &s.field
	h := field_history_for(f, s.serial)
	#partial switch ev.kind {
	case .Text, .IME_Marked:
		if !focused || app.beh.overlay_count > 0 do return false
		if ev.kind == .Text do field_history_sync(h, app.elapsed_sec)
		_ = field_handle_event(f, ev)
		return true
	case .Key_Down:
		if !focused || app.beh.overlay_count > 0 do return false
		if f.marked_len > 0 && (ev.key == .Enter || ev.key == .Escape) do return true // still composing
		#partial switch ev.key {
		case .Enter:
			chat_find_go(app, (ev.mods & MOD_SHIFT) != 0 ? -1 : 1)
			return true
		case .Escape:
			chat_find_close(app)
			return true
		case .Tab:
			return true
		}
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
			_, _ = edit_field_apply(f, cmd, false, h, app.elapsed_sec)
			return true
		}
		if (ev.mods & MOD_CMD) != 0 {
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
			case:
				return false // another shortcut runs; the bar stays
			}
		}
		_ = field_handle_event(f, ev)
		return true
	case .Mouse_Down:
		if app.beh.overlay_count > 0 do return false
		if !rect_contains(s.bar_r, ev.x, ev.y) {
			if focused do app.beh.focused_id = s.back_focus
			return false
		}
		switch {
		case rect_contains(s.close_r, ev.x, ev.y):
			chat_find_close(app)
		case rect_contains(s.prev_r, ev.x, ev.y):
			chat_find_go(app, -1)
		case rect_contains(s.next_r, ev.x, ev.y):
			chat_find_go(app, 1)
		case:
			app.beh.focused_id = ID_CHAT_FIND
			if f.marked_len > 0 do return true
			at := ff_text_index(field_str(f), ev.x - s.text_x, FIND_PT)
			if n := int(ev.key); n >= 2 {
				lo, hi := text_unit_range(field_str(f), at, n)
				pointer_select(f, lo, hi)
			} else {
				anchor := at
				if (ev.mods & MOD_SHIFT) != 0 do anchor = f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
				pointer_select(f, anchor, at)
				if anchor == at do f.sel_anchor = at
				s.drag = true
			}
		}
		return true
	case .Mouse_Move:
		if !s.drag do return false
		anchor := f.sel_anchor >= 0 ? f.sel_anchor : field_cursor(f)
		pointer_select(f, anchor, ff_text_index(field_str(f), ev.x - s.text_x, FIND_PT))
		if f.sel_anchor < 0 do f.sel_anchor = anchor
		return true
	case .Mouse_Up:
		if !s.drag do return false
		s.drag = false
		if f.sel_anchor == f.cursor do f.sel_anchor = -1
		return true
	}
	return false
}

// ── Colours ──────────────────────────────────────────────────────────────────

find_hit_color :: proc(th: ^Theme, current: bool) -> Color {
	if current do return Color{1.0, 0.62, 0.18, 1}
	return th.dark ? Color{0.78, 0.66, 0.24, 1} : Color{1.0, 0.87, 0.42, 1}
}

FIND_HIT_TEXT :: Color{0.08, 0.08, 0.08, 1}

// ── Chat hooks (main.odin) ───────────────────────────────────────────────────

// Before a chat's messages are drawn. True when find is searching this chat.
chat_find_chat_begin :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	s := &g_find
	s.frame_on = false
	if !s.open || s.kind != .Chat || live == nil || live.id != string(s.id_buf[:s.id_len]) do return false
	find_chat_sync(live)
	clear(&s.groups)
	resize(&s.msg_y, len(live.messages))
	for &y in s.msg_y do y = -1
	s.frame_on = true
	return true
}

// Where message `mi` starts, in document space (offset 0 = top of the chat).
chat_find_note_msg :: #force_inline proc(mi: int, doc_y: f32) {
	s := &g_find
	if s.frame_on && mi >= 0 && mi < len(s.msg_y) do s.msg_y[mi] = doc_y
}

// After message `mi` was drawn: the runs and pieces it recorded since (run_lo, seg_lo).
chat_find_note_runs :: proc(mi: int, wi: ^Words_Interact, run_lo, seg_lo: int) {
	s := &g_find
	if !s.frame_on do return
	append(&s.groups, Find_Group{msg = mi, run_lo = run_lo, run_hi = wi.run_count, seg_lo = seg_lo, seg_hi = wi.seg_count})
}

// Whether the bar belongs over this chat.
chat_find_targets :: proc(live: ^Store_Thread) -> bool {
	s := &g_find
	return s.open && s.kind == .Chat && live != nil && live.id == string(s.id_buf[:s.id_len])
}

FIND_ROOM :: f32(40) // the bar's height and its gap: room above the first message while it is open

@(private = "file")
Find_Room :: struct {
	tid:  [64]u8,
	n:    int,
	room: f32,
}
@(private = "file")
g_find_rooms: [MAX_SPLIT_PANES + 1]Find_Room

// Room above a chat's first message so the bar never covers it: FIND_ROOM while the bar is over
// this chat. When the room comes or goes, the offset moves by it, so what is read stays in place;
// only a chat scrolled to its very top moves down, which is what makes room for the bar there.
chat_find_room :: proc(live: ^Store_Thread, scroll: ^Scroll_Area, sel: ^Words_Selection) -> f32 {
	if live == nil || len(live.id) == 0 || len(live.id) > 64 do return 0
	want := chat_find_targets(live) ? FIND_ROOM : 0
	slot: ^Find_Room
	for &r in g_find_rooms do if r.n > 0 && string(r.tid[:r.n]) == live.id do slot = &r
	if slot == nil {
		if want == 0 do return 0
		for &r in g_find_rooms do if r.n == 0 { slot = &r; break }
		if slot == nil do slot = &g_find_rooms[0]
		slot^ = {}
		slot.n = copy(slot.tid[:], live.id)
	}
	if delta := want - slot.room; delta != 0 {
		if delta < 0 || scroll.offset > 0 do scroll.offset = max(0, scroll.offset + delta)
		if sel != nil do words_sel_shift(sel, delta)
		slot.room = want
	}
	if want == 0 do slot^ = {}
	return want
}

// Matches before byte `pos` of message `mi`: the pieces of a long reply above the first drawn one.
@(private = "file")
find_prefix_count :: proc(live: ^Store_Thread, mi, pos: int) -> int {
	s := &g_find
	if pos <= 0 || mi >= len(live.messages) do return 0
	for p in s.prefix do if p.msg == mi && p.pos == pos do return p.count
	src := live.messages[mi].text
	n := find_count(find_plain_md(src[:min(pos, len(src))]), s.qr[:])
	append(&s.prefix, Find_Prefix{mi, pos, n})
	return n
}

@(private = "file")
find_runs_fingerprint :: proc(runs: []Words_Text_Run, zoom_bits: u32) -> u64 {
	h: u64 = 14695981039346656037
	mix_u64 :: #force_inline proc(h, v: u64) -> u64 {
		return (h ~ v) * 1099511628211
	}
	h = mix_u64(h, (u64(zoom_bits) << 32) | u64(len(runs)))
	h = mix_u64(h, u64(text_fonts_gen())) // the pieces have their widths
	for &r, i in runs {
		flags: u64 = (u64(r.style) << 2) | (r.rtl ? 2 : 0)
		if i > 0 {
			p := runs[i - 1]
			new_line := abs(r.y_doc - p.y_doc) > 1.0 || r.r.x < p.r.x - 0.5
			apart := !new_line && r.r.x > p.r.x + p.r.w + 8.0
			ends_ws := len(p.text) > 0 && (p.text[len(p.text) - 1] == ' ' || p.text[len(p.text) - 1] == '\t')
			if (new_line && !ends_ws && !r.cont) || apart do flags |= 1
		}
		h = mix_u64(h, (u64(transmute(u32)r.size_pt) << 32) | flags)
		h = mix_u64(h, u64(len(r.text)))
		tb := transmute([]u8)r.text
		j := 0
		for j + 8 <= len(tb) {
			w := intrinsics.unaligned_load((^u64)(&tb[j]))
			h = mix_u64(h, w)
			j += 8
		}
		for ; j < len(tb); j += 1 {
			h = (h ~ u64(tb[j])) * 1099511628211
		}
	}
	return h
}

// After the chat was drawn, inside its clip: paints the matches on screen and scrolls toward the
// current one. Returns the offset to move to (move) and whether another frame is needed.
chat_find_chat_end :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, wi: ^Words_Interact, vp: Rect, scroll: ^Scroll_Area, th: ^Theme) -> (new_off: f32, move: bool, again: bool) {
	s := &g_find
	if !s.frame_on do return
	s.frame_on = false
	// Messages in view, for choosing where to start (single O(M) reverse pass).
	s.view_lo, s.view_hi = max(int), -1
	next := scroll.content_h
	for i := len(s.msg_y) - 1; i >= 0; i -= 1 {
		y := s.msg_y[i]
		if y < 0 do continue
		if y < scroll.offset + vp.h && next > scroll.offset {
			s.view_lo = min(s.view_lo, i)
			s.view_hi = max(s.view_hi, i)
		}
		next = y
	}
	cur := Find_Match{msg = -1, ord = -1}
	if s.cur >= 0 && s.cur < len(s.matches) do cur = s.matches[s.cur]
	cur_r: Rect
	cur_seen := false
	if len(s.qr) > 0 && len(s.matches) > 0 {
		zoom_bits := app != nil ? transmute(u32)app.ui_zoom : u32(0)
		pieces := make([dynamic]Find_Piece, 0, 32, context.temp_allocator)
		for g in s.groups {
			if g.msg >= len(s.msgs) || len(s.msgs[g.msg].offs) == 0 do continue
			Seg :: struct { lo, hi, base, pos: int }
			segs_buf: [8]Seg
			segs_dyn: [dynamic]Seg
			segs_n := 0
			use_dyn := false
			if !s.msgs[g.msg].user && g.seg_hi > g.seg_lo {
				cnt := g.seg_hi - g.seg_lo
				if cnt > len(segs_buf) {
					segs_dyn = make([dynamic]Seg, 0, cnt, context.temp_allocator)
					use_dyn = true
				}
				for k in g.seg_lo ..< g.seg_hi {
					hi := k + 1 < g.seg_hi ? wi.segs[k + 1].run : g.run_hi
					sg := Seg{wi.segs[k].run, hi, find_prefix_count(live, g.msg, wi.segs[k].pos), wi.segs[k].pos}
					if use_dyn {
						append(&segs_dyn, sg)
					} else {
						segs_buf[segs_n] = sg
						segs_n += 1
					}
				}
			} else {
				segs_buf[0] = Seg{g.run_lo, g.run_hi, 0, -1}
				segs_n = 1
			}
			segs := use_dyn ? segs_dyn[:] : segs_buf[:segs_n]
			for sg in segs {
				lo, hi := clamp(sg.lo, 0, wi.run_count), clamp(sg.hi, 0, wi.run_count)
				if hi <= lo do continue
				runs := wi.runs[lo:hi]
				rc := hi - lo
				fp := find_runs_fingerprint(runs, zoom_bits)
				base_slot := int(((u64(g.msg) * 2654435761) ~ (u64(sg.pos + 1) * 40503)) & (FIND_PIECE_CACHE_SLOTS - 1))
				entry: ^Find_Piece_Cache_Entry
				hit := false
				empty_slot: ^Find_Piece_Cache_Entry
				for probe in 0 ..< 4 {
					cand := &s.piece_cache[(base_slot + probe) & (FIND_PIECE_CACHE_SLOTS - 1)]
					if cand.valid && cand.msg == g.msg && cand.seg_pos == sg.pos && cand.run_count == rc && cand.q_serial == s.q_serial && cand.runs_fp == fp {
						entry = cand
						hit = true
						break
					}
					if !cand.valid && empty_slot == nil do empty_slot = cand
				}
				if !hit {
					if empty_slot != nil {
						entry = empty_slot
					} else {
						entry = &s.piece_cache[(base_slot + int(s.piece_evict & 3)) & (FIND_PIECE_CACHE_SLOTS - 1)]
						s.piece_evict += 1
					}
					clear(&pieces)
					_ = find_pieces(runs, s.qr[:], 0, &pieces)
					clear(&entry.pieces)
					for p in pieces {
						run := &runs[p.run]
						w0 := p.b0 > 0 ? measure_text(run.text[:p.b0], run.size_pt, run.style) : 0
						w1 := measure_text(run.text[:p.b1], run.size_pt, run.style)
						has_text := p.b1 > p.b0 && strings.trim_space(run.text[p.b0:p.b1]) != ""
						append(&entry.pieces, Find_Piece_Cached{
							run      = p.run,
							b0       = p.b0,
							b1       = p.b1,
							ord_rel  = p.ord,
							w0       = w0,
							w1       = w1,
							has_text = has_text,
						})
					}
					entry.valid = true
					entry.msg = g.msg
					entry.seg_pos = sg.pos
					entry.run_count = rc
					entry.q_serial = s.q_serial
					entry.runs_fp = fp
				}
				for cp in entry.pieces {
					run := &runs[cp.run]
					ord := sg.base + cp.ord_rel
					is_cur := i32(g.msg) == cur.msg && i32(ord) == cur.ord
					x0, x1 := find_piece_span_from_widths(run, cp.w0, cp.w1)
					r := find_piece_rect_from_span(run, x0, x1)
					draw_rect(dl, r, find_hit_color(th, is_cur), 3.0)
					if cp.has_text {
						hit_clip := clip_push(dl, Rect{r.x, run.r.y, r.w, run.r.h})
						draw_text_centered_y(dl, run.text[cp.b0:cp.b1], x0, run.r, run.size_pt, FIND_HIT_TEXT, run.style)
						dl.clip = hit_clip
					}
					if is_cur && !cur_seen {
						cur_r, cur_seen = r, true
					}
				}
			}
		}
	}
	if s.reveal <= 0 || cur.msg < 0 do return
	s.reveal -= 1
	again = true
	max_off := max(0, scroll.content_h - vp.h)
	if cur_seen {
		top, bot := vp.y + 48.0, vp.y + vp.h - 12.0
		if cur_r.y >= top && cur_r.y + cur_r.h <= bot {
			s.reveal = 0
			return
		}
		return clamp(scroll.offset + (cur_r.y - (vp.y + vp.h / 3)), 0, max_off), true, true
	}
	mi := int(cur.msg)
	if user_fold_reveal(live, mi) do return // in the hidden part of a long message: shown whole next frame
	if mi < len(s.msg_y) && s.msg_y[mi] >= 0 {
		next_y := scroll.content_h
		for j in mi + 1 ..< len(s.msg_y) do if s.msg_y[j] >= 0 { next_y = s.msg_y[j]; break }
		frac: f32 = 0
		if mi < len(s.msgs) && len(s.msgs[mi].plain) > 0 do frac = f32(cur.off) / f32(len(s.msgs[mi].plain))
		return clamp(s.msg_y[mi] + frac * (next_y - s.msg_y[mi]) - vp.h / 3, 0, max_off), true, true
	}
	chat_open_reach(live, mi) // above what the chat has laid out: lay it out from there
	return
}

@(private = "file")
find_piece_span_from_widths :: #force_inline proc(run: ^Words_Text_Run, w0, w1: f32) -> (x0, x1: f32) {
	if run.rtl {
		x1 = run.r.x + run.r.w - w0
		x0 = max(run.r.x, run.r.x + run.r.w - w1)
	} else {
		x0 = run.r.x + w0
		x1 = run.r.x + w1
	}
	return
}

@(private = "file")
find_piece_span :: proc(run: ^Words_Text_Run, p: Find_Piece) -> (x0, x1: f32) {
	w0 := p.b0 > 0 ? measure_text(run.text[:p.b0], run.size_pt, run.style) : 0
	w1 := measure_text(run.text[:p.b1], run.size_pt, run.style)
	return find_piece_span_from_widths(run, w0, w1)
}

@(private = "file")
find_piece_rect_from_span :: #force_inline proc(run: ^Words_Text_Run, x0, x1: f32) -> Rect {
	r0, r1 := max(x0 - 1.0, run.vis_x0), min(max(x0 + 1.0, x1 + 1.0), run.vis_x1)
	return Rect{r0, run.r.y + 1.0, max(0, r1 - r0), max(4.0, run.r.h - 2.0)} // 0 wide: scrolled out of its block
}

find_piece_rect :: proc(run: ^Words_Text_Run, p: Find_Piece) -> Rect {
	x0, x1 := find_piece_span(run, p)
	return find_piece_rect_from_span(run, x0, x1)
}

// The main chat: moves to the offset chat_find_chat_end asked for, as a search result does.
chat_find_scroll_main :: proc(app: ^App_State, off: f32) {
	chat_follow_show(app, off) // chat_follow.odin
}

// ── Terminal hooks (draw_terminal_pane) ──────────────────────────────────────

// True when find is searching this terminal (and its matches are current).
chat_find_term_on :: proc(ts: ^Term_Session) -> bool {
	s := &g_find
	if !s.open || s.kind != .Term || ts == nil || ts != s.term do return false
	if find_term_sync(ts, g_app.elapsed_sec) do s.t_pending = true
	return len(s.tmatches) > 0
}

// Marks the matched columns of absolute row `abs_row`: 1 = a match, 2 = the current one.
chat_find_term_row :: proc(abs_row: i64, mask: []u8) -> bool {
	s := &g_find
	lo, hi := 0, len(s.tmatches)
	for lo < hi {
		mid := (lo + hi) / 2
		if s.tmatches[mid].row < abs_row do lo = mid + 1
		else do hi = mid
	}
	any := false
	for i := lo; i < len(s.tmatches) && s.tmatches[i].row == abs_row; i += 1 {
		mt := s.tmatches[i]
		v: u8 = i == s.cur ? 2 : 1
		for c in max(0, int(mt.c0)) ..< min(len(mask), int(mt.c1)) do mask[c] = v
		any = true
	}
	return any
}

// After the terminal was drawn: scrolls to the current match and draws the bar. True when another
// frame is needed.
chat_find_term_end :: proc(dl: ^Draw_List, ts: ^Term_Session, vp: Rect, th: ^Theme) -> (again: bool) {
	s := &g_find
	if !s.open || s.kind != .Term || ts == nil || ts != s.term do return false
	again = s.t_pending
	if s.reveal > 0 && s.cur >= 0 && s.cur < len(s.tmatches) {
		s.reveal = 0
		row := s.tmatches[s.cur].row
		sb := ts.use_alt ? 0 : len(ts.sb_lines)
		rows := term_active_screen(ts).rows
		top := term_window_to_abs_row(ts, 0)
		if row < top || row >= top + i64(rows) {
			ts.scroll_offset = clamp(sb + rows / 3 - int(row), 0, sb)
			again = true
		}
	}
	chat_find_bar_draw(dl, &g_app, vp, th)
	return
}

// ── The bar ──────────────────────────────────────────────────────────────────

FIND_PT :: f32(13.0)

// Draws the bar over the top right of `vp` (the chat or terminal it searches).
chat_find_bar_draw :: proc(dl: ^Draw_List, app: ^App_State, vp: Rect, th: ^Theme) {
	s := &g_find
	if !s.open do return
	w := min(f32(320), vp.w - 24)
	if w < 180 || vp.h < 60 {
		s.bar_r = {}
		return
	}
	h := f32(34)
	r := Rect{vp.x + vp.w - w - 12, vp.y + 10, w, h}
	s.bar_r = r
	s.seen = true
	cf_glass := glass_enabled() && !glass_workspace_covered()
	cf_tok: Glass_Token
	if cf_glass {
		cf_tok = glass_surface_begin(dl, GLASS_ID_FIND_BAR, r, 9.0)
	} else {
		draw_surface(dl, r, 3, 9.0, th, 2)
	}
	defer if cf_glass do glass_surface_end(dl, cf_tok)
	live := !layer_blocked(app, .Sheet)
	mx, my := layer_mouse(app, .Sheet, app.mouse_x, app.mouse_y)
	bs := f32(24)
	cy := r.y + h * 0.5
	s.close_r = Rect{r.x + r.w - 6 - bs, cy - bs * 0.5, bs, bs}
	s.next_r = Rect{s.close_r.x - 2 - bs, s.close_r.y, bs, bs}
	s.prev_r = Rect{s.next_r.x - 2 - bs, s.close_r.y, bs, bs}

	cur, total := chat_find_count()
	label := ""
	if len(field_str(&s.field)) > 0 {
		if total == 0 {
			label = tr(app.locale, .No_Matches)
		} else {
			label = fmt.tprintf(tr(app.locale, .Find_Count), max(cur, 1), total)
		}
	}
	lw := len(label) > 0 ? measure_text(label, 12.0, .Regular) : 0
	lx := s.prev_r.x - 8 - lw
	if len(label) > 0 do draw_text_centered_y(dl, label, lx, Rect{lx, r.y, lw + 2, h}, 12.0, th.text_muted, .Regular)

	fx := r.x + 12
	s.field_r = Rect{fx, r.y, max(20, lx - 10 - fx), h}
	focused := app.beh.focused_id == ID_CHAT_FIND
	s.text_x = ff_line_draw(dl, s.field_r, &s.field, tr(app.locale, .Find_Placeholder), focused, th, &s.ime, FIND_PT)

	buttons := [3]struct { r: Rect, icon: UI_Icon, tip: Str_Id, key: string, on: bool }{
		{s.prev_r, .Chevron_Up, .Find_Previous, "⇧⌘G", total > 0},
		{s.next_r, .Chevron_Down, .Find_Next, "⌘G", total > 0},
		{s.close_r, .X_Close, .Find_Close, "Esc", true},
	}
	for b, i in buttons {
		hov := live && rect_contains(b.r, mx, my)
		if hov && b.on do draw_rect(dl, b.r, th.hover_fill, 6.0)
		col := b.on ? (hov ? th.text : th.text_secondary) : th.text_muted
		draw_ui_icon(dl, b.icon, b.r.x + b.r.w * 0.5, b.r.y + b.r.h * 0.5, 13.0, col)
		tip(b.r, tr(app.locale, b.tip), key_label(b.key), 9100 + i, !live)
	}
}

chat_find_cursor_at :: proc(x, y: f32) -> bool {
	return g_find.open && rect_contains(g_find.field_r, x, y)
}

// End of the frame: the input method's anchor, and closing when the view it searched is gone.
chat_find_frame_end :: proc(app: ^App_State, out_ime: ^[4]f32) -> (again: bool) {
	s := &g_find
	if !s.open do return false
	if kind, ts := find_target(app); app.beh.overlay_count == 0 && (kind != s.kind || ts != s.term || agent_id(&app.agents[app.active_agent]) != string(s.id_buf[:s.id_len])) {
		chat_find_close(app) // another session, or a page over it
		return true
	}
	if s.seen {
		s.missed = 0
		if out_ime != nil && app.beh.focused_id == ID_CHAT_FIND do out_ime^ = s.ime
	} else {
		s.missed += 1
		s.bar_r = {}
		again = true
		if s.missed > 30 do chat_find_close(app)
	}
	s.seen = false
	return
}
