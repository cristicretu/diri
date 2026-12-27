package diri

// Messages waiting behind a running agent, drawn in the chat under the working line, in the order they
// will go. A dashed outline waits: it isn't sent yet, and Steer can still send it now. Filled goes next:
// it was steered already, so it looks as it will in the chat (followup_queue.odin has the rules).
//
//   click      opens it in place: the composer's box takes its spot (composer_go.odin)
//   drag       changes the order; let go above the working line and the agent reads it now
//   "Steer"    one word for all of them. It rests beside the first and goes to the one pointed at; with
//              Shift held on it, it means every one. "Send" while the agent is stopped.
//   ×          beside the one pointed at: removes it

import "core:fmt"
import "core:hash"
import "core:strings"

QCHAT_GAP      :: f32(8)
QCHAT_TOP      :: f32(6)
QCHAT_PAD_X    :: f32(14)
QCHAT_PAD_Y    :: f32(9)
QCHAT_LH       :: f32(20)
QCHAT_WORD_PT  :: f32(13)
QCHAT_WORD_GAP :: f32(12)
QCHAT_X_W      :: f32(24) // the × and the space around it
QCHAT_STEER_Y  :: f32(16) // this far above the first one counts as over the working line
QCHAT_REST_SEC :: 0.26    // the word stays this long after the pointer leaves
QCHAT_DUR      :: f32(0.2)

Composer_Queue_Row_Hit :: struct {
	queue_idx: int,
	r:         Rect,
}

Composer_Followup_Hit :: struct {
	rows:      [24]Composer_Queue_Row_Hit,
	row_count: int,
	steer_r:   Rect, // the word
	steer_idx: int,  // whose it is
	x_r:       Rect, // the ×, only while one is pointed at
	x_idx:     int,
}

@(private = "file")
Qc_Slide :: struct {
	key: u64,
	y:   f32, // from the top of the list
	sp:  Spring,
}

// One as it was last drawn, so the move into the chat starts there (home_send.odin).
@(private = "file")
Qc_Row :: struct {
	key, words: u64,
	r:          Rect,
	x, y, pt:   f32,
	filled:     bool,
}

@(private = "file")
Qc :: struct {
	rows:     [24]Qc_Row,
	row_n:    int,
	msg_n:    int, // messages in the chat then
	tid:      [64]u8,
	tid_n:    int,
	slides:   [24]Qc_Slide,
	slid_n:   int,
	clock:    f64,
	// the word
	on:       [64]u8, // the message last pointed at
	on_n:     int,
	left_at:  f64,
	removed:  bool, // just now, with the ×: what slides under the pointer waits for it to move
	rest:     bool,
	rest_x:   f32,
	rest_y:   f32,
	word:     [2]Spring, // how far it still is from its place
	word_at:  [2]f32,
	word_on:  bool,
	all:      bool, // Shift is held on it
	// dragging
	press:    bool,
	drag:     bool,
	id:       [64]u8,
	id_n:     int,
	x0, y0:   f32,
	grab:     f32, // from the message's top to the pointer
	y:        f32,
	before:   int, // where it lands among the others
	steer:    bool, // let go here and it goes now
	lifted:   f32, // where it is on screen
}

@(private = "file", thread_local) // tests draw on several threads
g_qc: Qc

@(thread_local)
g_queue_motion: bool // tests draw messages at rest unless they ask for the slide

qchat_dragging :: proc() -> bool {return g_qc.drag}
qchat_pointer_y :: proc() -> f32 {return g_qc.y}

@(private = "file")
qc_ends_with_quote :: proc(s: string) -> bool {
	t := strings.trim_right(s, " \t\r\n")
	if len(t) == 0 do return false
	line := t[strings.last_index_byte(t, '\n') + 1:]
	return strings.has_prefix(line, ">")
}

qc_text :: proc(q: ^Queued_Message) -> string {
	body := inline_quotes_to_runes(inline_refs_to_runes(prompt_strip_side(q.prompt), q.attachments[:])) // numbers, as in the chat
	if len(q.attachments) > 0 {
		if qc_ends_with_quote(body) do body = fmt.tprintf("%s\n+%d", strings.trim_right(body, "\r\n"), len(q.attachments))
		else do body = fmt.tprintf("%s  +%d", body, len(q.attachments))
	}
	return privacy_mode_active() ? privacy_redact_text(body, context.temp_allocator) : body
}

// The dashes' colour: more than a whole border's, as the gaps take some of it away.
qchat_edge :: proc(th: ^Theme) -> Color {
	if theme_skin(th).id != .Default do return skin_waiting_edge(th)
	c := th.border_strong
	c[3] = min(c[3] * 1.8, 1)
	return c
}

// What the one word may become and the ×, so the messages never move for it.
@(private = "file")
qc_word_room :: proc(loc: Locale) -> f32 {
	return max(measure_text(tr(loc, .Queue_Steer_All), QCHAT_WORD_PT), measure_text(tr(loc, .Tip_Send), QCHAT_WORD_PT)) + QCHAT_WORD_GAP + 8 + QCHAT_X_W
}

@(private = "file")
qc_bubble :: proc(q: ^Queued_Message, w, pt: f32, loc: Locale) -> (disp: string, bw, bh, wrap, dx: f32, fold: User_Fold) {
	disp = qc_text(q)
	max_bw := max(120, min(user_bubble_max_w(w), w - qc_word_room(loc)))
	wrap = max(60, max_bw - QCHAT_PAD_X * 2)
	used, h, f := user_fold_measure(disp, wrap, pt, QCHAT_LH, false)
	bw, dx = user_bubble_fit(used, QCHAT_PAD_X, SPLIT_BUBBLE_R, max_bw)
	return disp, bw, h + QCHAT_PAD_Y * 2, wrap, dx, f
}

queue_chat_height :: proc(live: ^Store_Thread, w, pt: f32) -> (h: f32) {
	if live == nil || len(live.queued) == 0 do return
	h = QCHAT_TOP
	for &q in live.queued {
		_, _, bh, _, _, _ := qc_bubble(&q, w, pt, g_app.locale)
		if _, on := cgo_edit_of(q.id); on do bh = cgo_box_target_h()
		h += bh + QCHAT_GAP
	}
	return
}

queue_chat_draw :: proc(
	dl: ^Draw_List, live: ^Store_Thread, comp: Composer_Send, x, y, w, pt: f32,
	th: ^Theme, mx, my: f32, blocked: bool, hit: ^Composer_Followup_Hit, own := true,
) -> (h: f32, anim: bool) {
	hit^ = {}
	blocked := blocked
	spare: Qc // a split's other chats are only shown
	s := own ? &g_qc : &spare
	tid := live != nil ? live.id : ""
	if string(s.tid[:s.tid_n]) != tid[:min(len(tid), len(s.tid))] {
		s^ = {}
		s.tid_n = copy(s.tid[:], tid)
	}
	n := live != nil ? len(live.queued) : 0
	s.row_n, s.msg_n = 0, live != nil ? len(live.messages) : 0
	if s.removed {
		if !s.rest do s.rest, s.rest_x, s.rest_y = true, mx, my
		if n > 0 && abs(mx - s.rest_x) + abs(my - s.rest_y) < 5 do blocked = true
		else do s.removed, s.rest = false, false
	}
	if n == 0 {
		s.slid_n, s.drag, s.press, s.word_on, s.all = 0, false, false, false, false
		if own do qchat_watch_shift(false)
		return
	}
	dt := f32(clamp(g_app.elapsed_sec - s.clock, 0, 0.05))
	s.clock = g_app.elapsed_sec
	still := diri_os_reduce_motion()
	when ODIN_TEST do still = !g_queue_motion
	loc := g_app.locale

	Item :: struct {
		disp:             string,
		bw, bh, wrap, dx: f32,
		fold:             User_Fold,
		y:                f32,
		edit:             bool,
	}
	items := make([]Item, n, context.temp_allocator)
	held := -1
	for &q, i in live.queued {
		it := &items[i]
		it.disp, it.bw, it.bh, it.wrap, it.dx, it.fold = qc_bubble(&q, w, pt, loc)
		if eh, on := cgo_edit_of(q.id); on {
			it.edit, it.bh, it.bw = true, eh, w
		}
		if s.drag && q.id == string(s.id[:s.id_n]) do held = i
	}
	if s.drag && held < 0 do s.drag, s.press = false, false // the agent took it
	list := y + QCHAT_TOP

	// Where the held one would land: its top against the others' middles, so a tall one needs no longer trip.
	next := 0
	for next < n && live.queued[next].steer do next += 1
	if held >= 0 {
		top := s.y - s.grab
		s.lifted = top
		s.steer = top < list - QCHAT_STEER_Y
		at, k := list, 0
		s.before = 0
		for i in 0 ..< n {
			if i == held do continue
			if top > at + items[i].bh * 0.5 || k < next do s.before = k + 1
			at += items[i].bh + QCHAT_GAP
			k += 1
		}
	}
	at, k := list, 0
	for i in 0 ..< n {
		if i == held do continue
		if held >= 0 && !s.steer && k == s.before do at += items[held].bh + QCHAT_GAP
		items[i].y = at
		at += items[i].bh + QCHAT_GAP
		k += 1
	}
	h = QCHAT_TOP
	for &it in items do h += it.bh + QCHAT_GAP

	// They glide to a new place, so the eye can follow which one moved.
	old, old_n := s.slides, s.slid_n
	s.slid_n = 0
	for i in 0 ..< min(n, len(s.slides)) {
		sl := Qc_Slide{key = hash.fnv64a(transmute([]u8)live.queued[i].id), y = items[i].y - y}
		if i == held do sl.y = s.lifted - y
		else if !still do for o in old[:old_n] do if o.key == sl.key {
			sl.sp = o.sp
			sl.sp.value += o.y - sl.y
			anim |= spring_step(&sl.sp, dt, QCHAT_DUR, eps = SPRING_EPS_PX)
		}
		s.slides[i] = sl
		s.slid_n += 1
	}

	dash, quiet := qchat_edge(th), skin_waiting_ink(th)
	on, label_ink := skin_chat_label(th) // the word and the × are on the chat, not in a message
	over := -1
	for pass in 0 ..< 2 do for i in 0 ..< n {
		if (i == held) != (pass == 1) do continue
		q, it := &live.queued[i], &items[i]
		top := i == held ? s.lifted : it.y + (i < s.slid_n ? s.slides[i].sp.value : 0)
		if it.edit {
			cgo_edit_at(top)
			continue
		}
		br := Rect{x + w - it.bw, top, it.bw, it.bh}
		hov := !blocked && held < 0 && rect_contains(br, mx, my)
		if hov do over = i
		lit := s.all && held < 0
		filled := q.steer || (i == held && s.steer)
		if s.row_n < len(s.rows) {
			s.rows[s.row_n] = {hash.fnv64a(transmute([]u8)q.id), hash.fnv64a(transmute([]u8)q.prompt), br, br.x + it.dx, br.y + QCHAT_PAD_Y, pt, filled}
			s.row_n += 1
		}
		if hit.row_count < len(hit.rows) && held < 0 {
			hit.rows[hit.row_count] = {i, br}
			hit.row_count += 1
		}
		if own && i != held && home_send_take_bubble(live.id, i, q.prompt, br, br.x + it.dx, br.y + QCHAT_PAD_Y, it.wrap, pt, QCHAT_LH, it.disp, nil, it.fold, queued = true, filled = filled) do continue
		hand, hand_q0 := i != held ? phone_hand_for(&g_app, live.id, q.jid) : nil, dl.count // phone_hand.odin
		q_rad := skin_bubble_radius(th, SPLIT_BUBBLE_R)
		if i == held do draw_shadow(dl, br, q_rad, 18, 5, Color{0, 0, 0, th.dark ? 0.34 : 0.14})
		if filled {
			if !skin_draw_user_bubble(dl, br, th) do draw_surface(dl, br, 2, SPLIT_BUBBLE_R, th, 0)
		} else {
			if i == held do draw_rect(dl, br, surface_color(th, 1), q_rad)
			edge := lit ? th.text_muted : dash
			if skin_draw_waiting_bubble(dl, br, th) && lit do edge = th.text
			draw_dashed_outline(dl, br, q_rad, edge)
		}
		ink := th^
		if !filled && !lit && !hov && i != held do ink.text = quiet
		user_bubble_draw_content(dl, br, it.disp, it.disp, nil, 0, br.x + it.dx, br.y + QCHAT_PAD_Y, it.wrap, pt, QCHAT_LH, it.fold, &ink)
		if hand != nil do phone_hand_note(&g_app, hand, live.id, hand_q0, br, SPLIT_BUBBLE_R, dl.clip)
	}

	// The word.
	first := -1
	for &q, i in live.queued do if !q.steer && !items[i].edit {
		first = i
		break
	}
	if held >= 0 {
		s.word_on, s.all, s.on_n = false, false, 0
		if own do qchat_watch_shift(false)
		return h, true
	}
	on_i := -1 // the one pointed at: it has the ×, and the word unless it goes next already
	on_id := string(s.on[:s.on_n])
	for &q, i in live.queued do if q.id == on_id && !items[i].edit do on_i = i
	word_hov := false
	if at_i := on_i >= 0 ? on_i : first; at_i >= 0 { // keep it while the pointer is on the word or crossing to it
		br := Rect{x + w - items[at_i].bw, items[at_i].y, items[at_i].bw, items[at_i].bh}
		zone := Rect{br.x - qc_word_room(loc) - 8, br.y, qc_word_room(loc) + 8, br.h}
		word_hov = !blocked && rect_contains(zone, mx, my)
		if word_hov do on_i = at_i
	}
	if over >= 0 do on_i = over
	if over >= 0 || word_hov {
		s.left_at = 0
		s.on_n = copy(s.on[:], live.queued[on_i].id)
	} else if on_i < 0 {
		s.on_n = 0
	} else {
		if s.left_at == 0 do s.left_at = g_app.elapsed_sec
		if g_app.elapsed_sec - s.left_at >= QCHAT_REST_SEC || still {
			s.on_n, on_i = 0, -1
		} else {
			anim = true
		}
	}
	row :: proc(s: ^Qc, it: ^Item, i: int, right: f32) -> Rect {
		return {right - it.bw, it.y + (i < s.slid_n ? s.slides[i].sp.value : 0), it.bw, it.bh}
	}
	x_at: f32 // the ×'s right edge
	if on_i >= 0 do x_at = row(s, &items[on_i], on_i, x + w).x - 4
	if first < 0 || live.elsewhere { // T3 Code has the chat: nothing sends it sooner
		s.word_on, s.all = false, false
		if own do qchat_watch_shift(false)
		qc_remove_draw(dl, hit, on.text, label_ink, loc, on_i, on_i >= 0 ? row(s, &items[on_i], on_i, x + w) : {}, x_at, 0, mx, my, blocked)
		return
	}
	at_i := on_i >= 0 && !live.queued[on_i].steer ? on_i : first
	waiting := 0
	for &q in live.queued do if !q.steer do waiting += 1
	if !word_hov || waiting < 2 || !comp.busy do s.all = false
	label := tr(loc, !comp.busy ? .Tip_Send : s.all ? .Queue_Steer_All : .Queue_Steer)
	ww := measure_text(label, QCHAT_WORD_PT)
	br := row(s, &items[at_i], at_i, x + w)
	to := [2]f32{br.x - QCHAT_WORD_GAP, br.y + min(br.h, 38) * 0.5 - y}
	if s.word_on && !still {
		for &sp, a in s.word {
			sp.value += s.word_at[a] - to[a]
			anim |= spring_step(&sp, dt, 0.15, eps = SPRING_EPS_PX)
		}
	} else {
		s.word = {}
	}
	s.word_at, s.word_on = to, true
	hit.steer_r = Rect{to[0] - ww - 14, br.y, ww + 14 + QCHAT_WORD_GAP, br.h}
	hit.steer_idx = at_i
	whov := !blocked && rect_contains(hit.steer_r, mx, my)
	if own do qchat_watch_shift(whov && waiting > 1 && comp.busy)
	if whov && label_ink == on.text { // no brighter ink to answer the pointer with
		draw_rect(dl, Rect{to[0] - ww - 7 + s.word[0].value, to[1] + y + s.word[1].value - 11, ww + 14, 22}, on.hover_fill, skin_row_radius(th, 11))
	}
	draw_text_centered_y(dl, label, to[0] - ww + s.word[0].value, Rect{x, to[1] + y + s.word[1].value - 10, w, 20}, QCHAT_WORD_PT, whov ? on.text : label_ink)
	if comp.busy do tip_hov(whov, hit.steer_r, tr(loc, s.all ? .Tip_Steer_All : .Tip_Steer), s.all ? "⇧⌘↵" : at_i == first ? "⌘↵" : "")
	if !s.all { // with Shift the word means every one, and the × would look like it did too
		dx: f32
		if on_i == at_i do x_at, dx = hit.steer_r.x, s.word[0].value
		qc_remove_draw(dl, hit, on.text, label_ink, loc, on_i, on_i >= 0 ? row(s, &items[on_i], on_i, x + w) : {}, x_at, dx, mx, my, blocked)
	}
	return
}

// The × beside message `i`, at row `br`, ending at `right`. `dx`: still travelling with the word.
@(private = "file")
qc_remove_draw :: proc(dl: ^Draw_List, hit: ^Composer_Followup_Hit, ink_hov, ink: Color, loc: Locale, i: int, br: Rect, right, dx, mx, my: f32, blocked: bool) {
	if i < 0 || blocked do return
	hit.x_r, hit.x_idx = Rect{right - QCHAT_X_W, br.y, QCHAT_X_W, min(br.h, 38)}, i
	hov := rect_contains(hit.x_r, mx, my)
	draw_ui_icon(dl, .X_Close, hit.x_r.x + QCHAT_X_W - 6 + dx, hit.x_r.y + hit.x_r.h * 0.5, 12, hov ? ink_hov : ink)
	tip_hov(hov, hit.x_r, tr(loc, .Tip_Remove))
}

// Before the chat is drawn: one that was here a frame ago and is in the chat now goes there.
queue_chat_frame :: proc(app: ^App_State, live: ^Store_Thread) {
	s := &g_qc
	if s.row_n == 0 || live == nil || live.id != string(s.tid[:s.tid_n]) || cgo_away(app) do return
	rows := s.rows[:s.row_n]
	s.row_n = 0 // drawn again this frame
	from := s.msg_n
	for &r in rows {
		here := false
		for &q in live.queued do here |= hash.fnv64a(transmute([]u8)q.id) == r.key
		if here || !cgo_in_view(r.r) do continue
		for mi in from ..< len(live.messages) {
			m := &live.messages[mi]
			if !m.from_user || hash.fnv64a(transmute([]u8)m.text) != r.words do continue
			home_send_taken(live.id, m.text, mi, r.r, r.x, r.y, r.pt, QCHAT_LH, r.filled)
			break
		}
	}
}

// ── Doing things with them ───────────────────────────────────────────────────

qchat_find :: proc(live: ^Store_Thread, id: string) -> int {
	if live != nil do for &q, i in live.queued do if q.id == id do return i
	return -1
}

// Into the agent's turn, one or every one, in order.
queue_chat_steer :: proc(app: ^App_State, live: ^Store_Thread, idx: int, all := false) {
	if live == nil || len(live.queued) == 0 || !daemon_client_connected(&app.client) do return
	if all {
		for &q in live.queued do if !q.steer do daemon_client_steer_queued(&app.client, live.id, q.id)
	} else if idx >= 0 && idx < len(live.queued) {
		daemon_client_steer_queued(&app.client, live.id, live.queued[idx].id)
	}
	chat_follow_on_send(app, live.id, len(live.messages))
}

queue_chat_remove :: proc(app: ^App_State, live: ^Store_Thread, id: string) {
	i := qchat_find(live, id)
	if i < 0 || !daemon_client_connected(&app.client) do return
	_ = daemon_client_remove_queued(&app.client, live.id, id)
	queued_message_destroy(&live.queued[i])
	ordered_remove(&live.queued, i)
}

// Moves one to place `to` in the list.
queue_chat_move :: proc(app: ^App_State, live: ^Store_Thread, id: string, to: int) {
	id := strings.clone(id, context.temp_allocator)
	for _ in 0 ..< len(live.queued) {
		at := qchat_find(live, id)
		if at < 0 || at == to do return
		d := to > at ? 1 : -1
		if !queue_reorder_slice(live.queued[:], at, d) do return
		if daemon_client_connected(&app.client) do _ = daemon_client_reorder_queued(&app.client, live.id, id, d)
	}
}

queue_chat_mouse_down :: proc(app: ^App_State, live: ^Store_Thread, comp: Composer_Send, x, y: f32, mods: u32) -> bool {
	hit := &app.composer_followup_hit
	if live == nil || hit.row_count == 0 do return false
	if g_qc.removed do return true // the second half of a double-click
	if rect_contains(hit.x_r, x, y) && hit.x_idx < len(live.queued) {
		queue_chat_remove(app, live, strings.clone(live.queued[hit.x_idx].id, context.temp_allocator))
		hit.x_r, g_qc.removed, g_qc.rest = {}, true, false
		return true
	}
	if rect_contains(hit.steer_r, x, y) {
		queue_chat_steer(app, live, hit.steer_idx, comp.busy && (g_qc.all || (mods & MOD_SHIFT) != 0))
		return true
	}
	for r in hit.rows[:hit.row_count] do if rect_contains(r.r, x, y) && r.queue_idx < len(live.queued) {
		s := &g_qc
		s.press, s.drag = true, false
		s.id_n = copy(s.id[:], live.queued[r.queue_idx].id)
		s.x0, s.y0, s.y, s.grab = x, y, y, y - r.r.y
		return true
	}
	return false
}

// True while one is being held: nothing else should see the pointer.
queue_chat_mouse_move :: proc(app: ^App_State, live: ^Store_Thread, x, y: f32, mods: u32) -> bool {
	s := &g_qc
	if !s.press {
		s.all = (mods & MOD_SHIFT) != 0 && rect_contains(app.composer_followup_hit.steer_r, x, y)
		return false
	}
	i := qchat_find(live, string(s.id[:s.id_n]))
	if i < 0 do return false
	if !s.drag && !live.queued[i].steer && abs(x - s.x0) + abs(y - s.y0) > 5 {
		if cgo_away(app) do cgo_go(app, {}) // the one being edited keeps its words
		s.drag, s.lifted = true, s.y0 - s.grab
	}
	s.y = y
	return s.drag
}

queue_chat_mouse_up :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	s := &g_qc
	if !s.press do return false
	s.press = false
	id := strings.clone(string(s.id[:s.id_n]), context.temp_allocator)
	i := qchat_find(live, id)
	if !s.drag {
		if i >= 0 do queue_chat_edit(app, live, i)
		return true
	}
	s.drag = false
	if i < 0 do return true
	// It settles from where the hand left it.
	for &sl in s.slides[:s.slid_n] do if sl.key == hash.fnv64a(transmute([]u8)id) do sl.sp = {}
	if s.steer do queue_chat_steer(app, live, i)
	else do queue_chat_move(app, live, id, s.before)
	return true
}

// Back where it was.
queue_chat_cancel :: proc() -> bool {
	if !g_qc.press do return false
	was := g_qc.drag
	g_qc.press, g_qc.drag = false, false
	return was
}

queue_chat_edit :: proc(app: ^App_State, live: ^Store_Thread, i: int) {
	if split_active_index(app) >= 0 { // a split's box stays at its pane's end
		_ = edit_queued_message_in_composer(app, live.id, i)
		return
	}
	cgo_go(app, cgo_queue_place(live.queued[i].id))
}

// ── Shift, which sends no key of its own ─────────────────────────────────────

when ODIN_OS == .Darwin {
	foreign import qchat_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign qchat_lib {
		diri_os_watch_shift :: proc(on: bool) ---
	}
}

// While the pointer rests on the word, pressing or letting go of Shift arrives as a mouse move.
@(private = "file")
qchat_watch_shift :: proc(on: bool) {
	when ODIN_OS == .Darwin && !ODIN_TEST do diri_os_watch_shift(on)
}
