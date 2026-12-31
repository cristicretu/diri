package diri

import "core:fmt"
import "core:math"
import "core:strings"

// Who is on a to-do, and how it stands, in the note itself (notes_chat.odin has the link).
//
// The agent is a badge with its name, joined to its to-do by one flat line while there is something
// going on: solid is working, the waiting colour is a question for you, an outline with a tick is done,
// grey is done and read. With room beside the text it stands there, level with the to-do, and says the
// step it is on or how its answer starts. In a narrower pane it stands in the left margin, where the
// line takes nothing from the text, and only its name follows the to-do's words.
//
// A question opens under the to-do and is answered there. A click on a finished agent opens its answer
// in the same place.

NOTE_COL_W      :: f32(672)
NOTE_SIDE_MIN   :: f32(920) // narrower than this, the text would have to give way for the agents
NOTE_SIDE_GAP   :: f32(28)
NOTE_SIDE_W     :: f32(200) // what the text moves over for; there is often more
NOTE_SIDE_MAX   :: f32(240)
NOTE_BADGE      :: f32(18)
NOTE_BADGE_LEFT :: f32(26) // from the text's column, in the margin
NOTE_LINE_W     :: f32(1.75)
NOTE_LINE_S     :: f32(0.24)
NOTE_ANSWER_MAX :: 700 // bytes of an answer shown in the note; the rest is in the chat

Note_Agent_State :: enum u8 {
	Gone, // closed or offline: only the way to its chat
	Working,
	Asks,
	Done, // not read yet
	Read,
	Failed,
}

// What stays free at the right edge: some skins always show their scrollbar there.
@(private = "file")
note_side_pad :: proc() -> f32 {
	return max(14, skin_scrollbar_gutter() + 8)
}

// Where the text stands. Below 428 the margins give way first, down to what the grip and the badges need.
// With agents beside it, it moves left as far as they need and never wraps differently for them.
note_column :: proc(ed: ^Note_Editor_State, vp: Rect, dt: f32) -> (x, w: f32, anim: bool) {
	was_w := ed.slide_w
	ed.slide_w = vp.w
	ed.side = vp.w >= NOTE_SIDE_MIN
	if vp.w < 428 {
		left := math.round(clamp(28 + (vp.w - 300) * 0.25, 28, 60))
		right := max(left - 14 * clamp((428 - vp.w) / 128, 0, 1), note_side_pad())
		return vp.x + left, max(80, vp.w - left - right), false
	}
	w = min(NOTE_COL_W, vp.w - 120)
	x = (vp.w - w) * 0.5
	ed.slide.target = 0
	if ed.side do for &b in ed.doc.blocks do if b.kind == .Todo_Item && b.chat.n > 0 {
		ed.slide.target = max(0, x - max(54, vp.w - note_side_pad() - NOTE_SIDE_W - NOTE_SIDE_GAP - w))
		break
	}
	if was_w != vp.w || g_marks_still do ed.slide = spring_init(ed.slide.target)
	else do anim = spring_step(&ed.slide, dt, 0.2, 0, 0.3)
	return math.floor(vp.x + x - ed.slide.value), w, anim
}

// Once a frame, before anything is placed: notices a to-do that got or lost its agent, and what is under
// it opening or closing.
note_agents_step :: proc(ed: ^Note_Editor_State, ts: Note_Typeset) {
	ed.hit_n = 0
	for &b, i in ed.doc.blocks {
		g := &ed.geom[i]
		key := b.kind == .Todo_Item && b.chat.n > 0 && !b.checked ? b.chat.id : {}
		if g.agent != key {
			g.agent = key
			g.said, g.under = 0, -1
			// Drawn from the to-do only when it was just sent, not when the note opens or lines move.
			g.line, g.line_on = -1, false
			if g_note_fold.key != 0 && g_note_fold.key == note_fold_key(ed, &b) do g.line = 0
		}
		if key == {} || (note_ask_on(ed) && b.id == g_note_chat.block) do continue
		h := note_card(nil, ed, i, 0, ts, nil, LAYER_AWAY, LAYER_AWAY, true)
		if g.under >= 0 && (g.under > 0) != (h > 0) do note_fold_from(ed, i, g.under)
		g.under = h
	}
}

// ── In the margin: the name after the to-do's words ─────────────────────────

// Its place on the last row of the words, or on a row of its own when that is full. Returns the height
// with it. A failure is said, so it always has the row.
note_agent_name_place :: proc(ed: ^Note_Editor_State, i: int, x, y, w, h, end: f32, ts: Note_Typeset) -> f32 {
	b := &ed.doc.blocks[i]
	if ed.side || b.chat.n == 0 || b.checked do return h
	row := note_chat_row(&g_app, string(b.chat.id[:b.chat.n]))
	nw := min(w, measure_text(row.name, ts.caption_pt, .Semibold))
	if row.state != .Failed && end + 8 + nw <= x + w {
		ed.geom[i].name = Rect{end + 8, y + h - ts.body_lh, nw, ts.body_lh}
		return h
	}
	ed.geom[i].name = Rect{x, y + h, row.state == .Failed ? w : nw, ts.body_lh}
	return h + ts.body_lh
}

// What of it the height of the to-do depends on (note_block_layout_key).
note_agent_layout_bits :: proc(b: ^Note_Block) -> u64 {
	if b.kind != .Todo_Item || b.chat.n == 0 || b.checked do return 0
	row := note_chat_row(&g_app, string(b.chat.id[:b.chat.n]))
	return text_hash(row.name) << 1 | (row.state == .Failed ? 1 : 0)
}

// ── The badge, its line and its words ───────────────────────────────────────

@(private = "file")
note_agent_fill :: proc(row: Note_Chat_Row, th: ^Theme) -> Color {
	#partial switch row.state {
	case .Asks:   return th.status_waiting
	case .Failed: return th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626)
	}
	return agent_logo_tint(row.logo, th)
}

@(private = "file")
note_badge_draw :: proc(dl: ^Draw_List, r: Rect, row: Note_Chat_Row, fill: Color, hot: bool, th: ^Theme) {
	cx, cy, rad := r.x + r.w * 0.5, r.y + r.h * 0.5, r.w * 0.5
	ink := fill[0] * 0.30 + fill[1] * 0.59 + fill[2] * 0.11 > 0.5 ? Color{0.07, 0.07, 0.08, 1} : Color{1, 1, 1, 1}
	switch row.state {
	case .Gone:
	case .Working, .Failed:
		draw_rect(dl, r, fill, rad)
		draw_agent_logo(dl, row.logo, cx, cy, 11, ink)
	case .Asks:
		draw_rect(dl, r, fill, rad)
		draw_text_center(dl, "?", r, 12, ink, .Bold)
	case .Done:
		draw_rect(dl, r, {}, rad, fill, 1.5)
		draw_ui_icon(dl, .Check, cx, cy, 10, fill)
	case .Read:
		draw_rect(dl, r, th.hover_fill, rad)
		draw_agent_logo(dl, row.logo, cx, cy, 11, hot ? th.text : th.text_muted)
	}
}

note_agent_draw :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, vp: Rect, ts: Note_Typeset, th: ^Theme, mx, my, dt: f32, blocked: bool) -> (anim: bool) {
	b, g := &ed.doc.blocks[i], &ed.geom[i]
	if g.agent == {} do return
	row := note_chat_row(&g_app, string(b.chat.id[:b.chat.n]))
	asking := note_ask_on(ed)
	live := !blocked && !asking && !ed.drag_active && !ed.slash.open && !ed.blk.marquee
	start := dl.count
	defer if asking do mln_fade(dl, start, note_lamp_alpha(min(g.lamp, 0)), 0)

	// The line grows from the to-do when it starts, and fades where it stands when it ends.
	on := row.state == .Working || row.state == .Asks
	if g.line < 0 || g_marks_still do g.line = on ? 1 : 0
	else if on && !g.line_on do g.line = 0
	g.line_on = on
	if to: f32 = on ? 1 : 0; g.line != to {
		g.line = on ? min(1, g.line + dt / NOTE_LINE_S) : max(0, g.line - dt / 0.15)
		anim = g.line != to
	}
	if h := text_hash(row.label) | 1; h != g.said { // another step takes the words' place
		g.said_t = g.said == 0 || g_marks_still ? 1 : 0
		g.said = h
	}
	if g.said_t < 1 {
		g.said_t = min(1, g.said_t + dt / 0.14)
		anim |= g.said_t < 1
	}

	cy := g.block.y + ts.body_lh * 0.5
	fill := note_agent_fill(row, th)
	line, badge: Rect
	col_r := ed.content_x + ed.content_w
	if ed.side {
		badge = Rect{col_r + NOTE_SIDE_GAP, math.round(cy - NOTE_BADGE * 0.5), NOTE_BADGE, NOTE_BADGE}
		from := g.block.h > ts.body_lh * 1.5 ? col_r + 6 : min(g.end + 10, col_r + 6)
		line = Rect{from, cy - NOTE_LINE_W * 0.5, badge.x - from, NOTE_LINE_W}
	} else {
		badge = Rect{ed.content_x - NOTE_BADGE_LEFT, math.round(cy - NOTE_BADGE * 0.5), NOTE_BADGE, NOTE_BADGE}
		from := badge.x + badge.w
		line = Rect{from, cy - NOTE_LINE_W * 0.5, note_text_x(ed, i, ts) - ts.check_sz - ts.check_gap - from, NOTE_LINE_W}
	}
	if row.state == .Gone do badge.w = 0

	// What it says, and where it is pressed.
	words := g.name
	if ed.side {
		x := row.state == .Gone ? badge.x : badge.x + NOTE_BADGE + 7
		words = Rect{x, g.block.y, max(0, min(NOTE_SIDE_MAX + col_r + NOTE_SIDE_GAP, vp.x + vp.w - note_side_pad()) - x), ts.body_lh}
	}
	nw := min(words.w, measure_text(row.name, ts.caption_pt, .Semibold) + 1)
	said := ed.side || row.state == .Failed ? row.label : ""
	lw := len(said) > 0 ? clamp(measure_text(said, ts.caption_pt, .Regular) + 1, 0, max(0, words.w - nw - 6)) : 0
	hit := Rect{words.x - 4, words.y, nw + (lw > 0 ? lw + 6 : 0) + 8, words.h}
	hot := live && (rect_contains(hit, mx, my) || rect_contains(badge, mx, my))
	if live {
		g.action, g.action_id, g.action_offset = hit, text_hash(b.id), scroll_shown(&ed.scroll)
		if badge.w > 0 {
			if ed.side do g.action = Rect{badge.x, hit.y, hit.x + hit.w - badge.x, hit.h}
			else do g.badge, g.handle = badge, badge // it stands where the grip would, and is one
		}
	}

	if g.line > 0 && badge.w > 0 {
		c := fill
		if on do line.w *= 1 - (1 - g.line) * (1 - g.line)
		else do c[3] *= g.line
		draw_rect(dl, line, c, NOTE_LINE_W * 0.5)
	}
	if badge.w > 0 do note_badge_draw(dl, badge, row, fill, hot, th)
	quiet := row.state == .Read || row.state == .Gone
	ink := quiet && !hot ? th.text_muted : row.state == .Asks && th.dark ? fill : th.text
	draw_text_ellipsized(dl, row.name, words.x, words, nw, ts.caption_pt, ink, quiet ? .Regular : .Semibold)
	if lw > 24 {
		k := 1 - (1 - g.said_t) * (1 - g.said_t)
		c := hot || row.state == .Done || row.state == .Failed ? th.text : row.state == .Asks ? ink : quiet ? th.text_muted : th.text_secondary
		from := dl.count
		draw_text_ellipsized(dl, said, words.x + nw + 6, words, lw, ts.caption_pt, c, .Regular)
		mln_fade(dl, from, k, 0)
	}
	if hot do note_chat_tip(ed.side ? g.action : hit, len(row.label) > 0 ? fmt.tprintf("%s · %s", row.name, row.label) : row.name, true, 1580 + i)
	return
}

// A press on the agent: its answer opens under the to-do. Anything else about it is in its chat.
note_agent_press :: proc(app: ^App_State, ed: ^Note_Editor_State, i: int) {
	b := &ed.doc.blocks[i]
	tid := string(b.chat.id[:b.chat.n])
	if row := note_chat_row(app, tid); row.state == .Done || row.state == .Read {
		if ed.answer_open == b.chat.id {
			ed.answer_open = {}
			return
		}
		if len(note_agent_answer(app, tid)) > 0 {
			ed.answer_open = b.chat.id
			mark_agent_seen(app, find_agent_idx_by_id(app, tid))
			return
		}
	}
	note_chat_open(app, ed, i)
}

// ── What opens under the to-do ──────────────────────────────────────────────

Note_Card_Hit :: struct {
	r:      Rect,
	block:  u64,
	option: int, // -1 = the chat
	ask:    u64, // the question it was drawn for
}

// The question just answered here, until the daemon says so too: it isn't asked twice.
@(private = "file")
g_note_answered: struct {ask: u64, at: f64}

@(private = "file")
note_ask_id :: proc(live: ^Store_Thread) -> u64 {
	return text_hash(live.id) * 31 ~ text_hash(live.pending_ask.id)
}

note_answered :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	return g_note_answered.ask != 0 && g_note_answered.ask == note_ask_id(live) && app.elapsed_sec - g_note_answered.at < 10
}

// Only a single choice can be made here. The rest is asked in the chat, with room for it.
@(private = "file")
note_ask_options :: proc(p: ^Pending_Ask) -> []Agent_Question_Option {
	if len(p.questions) != 1 || p.questions[0].multi_select do return nil
	return p.questions[0].options[:]
}

// The words of its last answer.
@(private = "file")
note_agent_answer :: proc(app: ^App_State, tid: string) -> string {
	live := app_store_thread_for_agent(app, find_agent_idx_by_id(app, tid))
	if live == nil do return ""
	#reverse for &m in live.messages {
		if m.from_user do break
		if said := strings.trim_space(reply_visible_text(&m)); len(said) > 0 do return said
	}
	return ""
}

// Measures with no `dl`. 0 = nothing is open under this to-do.
note_card :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, y: f32, ts: Note_Typeset, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	b := &ed.doc.blocks[i]
	if b.chat.n == 0 || b.checked do return 0
	tid := string(b.chat.id[:b.chat.n])
	none: Theme // measuring draws nothing
	th := th == nil ? &none : th
	x := note_text_x(ed, i, ts)
	w := max(40, ed.content_x + ed.content_w - x)
	h := ts.space_item
	live := app_store_thread_for_agent(&g_app, find_agent_idx_by_id(&g_app, tid))
	state := note_chat_row(&g_app, tid).state
	hit := Note_Card_Hit{block = text_hash(b.id), option = -1}
	link_x := x
	switch {
	case live != nil && state == .Asks && pending_ask_active(&live.pending_ask):
		q := &live.pending_ask.questions[0]
		hit.ask = note_ask_id(live)
		h += draw_note_rich_text(dl, q.question, x, y + h, w, ts.body_pt, ts.body_lh, .Regular, th.text, th, caption_pt = ts.caption_pt)
		pad := ts.check_sz + ts.check_gap
		for &o, oi in note_ask_options(&live.pending_ask) {
			h += ts.space_item
			link_x = x + pad
			top := h
			_, oh := measure_text_wrapped(o.label, w - pad, ts.body_pt, ts.body_lh, .Regular) // whole: they may differ at the end
			dh: f32
			if len(o.description) > 0 do _, dh = measure_text_wrapped(o.description, w - pad, ts.caption_pt, ts.caption_lh, .Regular)
			h += oh + dh
			if dl == nil do continue
			r := Rect{x, y + top - 1, w, oh + dh + 2}
			hot := !blocked && rect_contains(r, mx, my)
			d := ts.check_sz - 2
			draw_rect(dl, Rect{x + 1, y + top + (ts.body_lh - d) * 0.5, d, d}, {}, d * 0.5, hot ? th.text : note_border_color(th), 1.5)
			_ = draw_text_wrapped(dl, o.label, link_x, y + top, w - pad, ts.body_pt, ts.body_lh, hot ? th.text : th.text_secondary, .Regular)
			if dh > 0 do _ = draw_text_wrapped(dl, o.description, link_x, y + top + oh, w - pad, ts.caption_pt, ts.caption_lh, th.text_muted, .Regular)
			hit.r, hit.option = r, oi
			note_card_hit(ed, hit)
		}
	case ed.answer_open == b.chat.id && (state == .Done || state == .Read):
		text := note_agent_answer(&g_app, tid)
		if len(text) == 0 do return 0
		left, first := NOTE_ANSWER_MAX, true
		for raw in strings.split_lines_iterator(&text) {
			line := strings.trim_space(raw)
			if len(line) == 0 do continue
			if left <= 0 || strings.has_prefix(line, "```") || line[0] == '|' do break // what needs the chat's width
			if t := strings.trim_left(line, "#"); len(t) < len(line) && len(t) > 0 && t[0] == ' ' do line = t[1:]
			else if strings.has_prefix(line, "- ") || strings.has_prefix(line, "* ") do line = fmt.tprintf("•\u00a0%s", line[2:])
			if len(line) > left {
				cut := strings.last_index_byte(line[:left], ' ')
				if cut < 0 do for cut = left; cut > 0 && line[cut] & 0xC0 == 0x80; do cut -= 1
				line = fmt.tprintf("%s…", line[:cut])
				left = 0
			} else do left -= len(line)
			if !first do h += ts.space_item
			first = false
			h += draw_note_rich_text(dl, line, x, y + h, w, ts.body_pt, ts.body_lh, .Regular, th.text, th, caption_pt = ts.caption_pt)
		}
	case: return 0
	}
	h += ts.space_item
	label := note_chat_words(.Open)
	r := Rect{link_x, y + h, min(w, measure_text(label, ts.body_pt, .Regular) + 1), ts.body_lh}
	if dl != nil {
		hot := !blocked && rect_contains(r, mx, my)
		draw_text_ellipsized(dl, label, r.x, r, r.w, ts.body_pt, hot ? th.text : th.text_muted, .Regular)
		hit.r, hit.option = r, -1
		note_card_hit(ed, hit)
	}
	return h + ts.body_lh + ts.space_item
}

@(private = "file")
note_card_hit :: proc(ed: ^Note_Editor_State, hit: Note_Card_Hit) {
	if ed.hit_n >= len(ed.hits) do return
	ed.hits[ed.hit_n], ed.hit_n = hit, ed.hit_n + 1
	ed.hits_offset = scroll_shown(&ed.scroll)
}

note_card_over :: proc(ed: ^Note_Editor_State, x, y: f32) -> bool {
	for h in ed.hits[:ed.hit_n] do if rect_contains(h.r, x, y) do return true
	return false
}

note_card_press :: proc(app: ^App_State, ed: ^Note_Editor_State, x, y: f32, clicks: int) -> bool {
	if clicks > 1 && app.elapsed_sec - g_note_answered.at < 0.6 do return true // the double-click that answered
	for h in ed.hits[:ed.hit_n] do if rect_contains(h.r, x, y) {
		if ed.hits_offset != scroll_shown(&ed.scroll) do return true
		for &b in ed.doc.blocks do if text_hash(b.id) == h.block && b.chat.n > 0 {
			if h.option < 0 {
				note_chat_show(app, b.chat)
				return true
			}
			live := app_store_thread_for_agent(app, find_agent_idx_by_id(app, string(b.chat.id[:b.chat.n])))
			if live == nil || !pending_ask_active(&live.pending_ask) || note_ask_id(live) != h.ask do return true
			opts := note_ask_options(&live.pending_ask)
			if h.option >= len(opts) do return true
			if !daemon_client_connected(&app.client) || !daemon_client_ask_answer(&app.client, live.id, live.pending_ask.id, {opts[h.option].label}) {
				note_chat_notice(.Unavailable)
				return true
			}
			g_note_answered = {h.ask, app.elapsed_sec}
			return true
		}
		return true
	}
	return false
}
