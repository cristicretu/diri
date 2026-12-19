package diri

// Messages waiting behind a running agent, drawn in the chat under the working line, in the order they
// will go. An outline waits; filled goes next (followup_queue.odin has the rules).
//
//   click      opens it in place: the composer's box takes its spot (composer_go.odin)
//   right-click  Edit, Remove
//   drag       changes the order; let go above the working line and the agent reads it now
//   "Steer"    one word for all of them. It rests beside the first and goes to the one pointed at; with
//              Shift held on it, it means every one. "Send" while the agent is stopped.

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
	on:       [64]u8, // the message it was last moved to
	on_n:     int,
	left_at:  f64,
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
qc_text :: proc(q: ^Queued_Message) -> string {
	body := prompt_strip_side(q.prompt)
	if len(q.attachments) > 0 do body = fmt.tprintf("%s  +%d", body, len(q.attachments))
	return privacy_mode_active() ? privacy_redact_text(body, context.temp_allocator) : body
}

// What the one word may become, so the messages never move for it.
@(private = "file")
qc_word_room :: proc(loc: Locale) -> f32 {
	return max(measure_text(tr(loc, .Queue_Steer_All), QCHAT_WORD_PT), measure_text(tr(loc, .Tip_Send), QCHAT_WORD_PT)) + QCHAT_WORD_GAP + 8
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
	spare: Qc // a split's other chats are only shown
	s := own ? &g_qc : &spare
	tid := live != nil ? live.id : ""
	if string(s.tid[:s.tid_n]) != tid[:min(len(tid), len(s.tid))] {
		s^ = {}
		s.tid_n = copy(s.tid[:], tid)
	}
	n := live != nil ? len(live.queued) : 0
	s.row_n, s.msg_n = 0, live != nil ? len(live.messages) : 0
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
		if i == held do draw_shadow(dl, br, SPLIT_BUBBLE_R, 18, 5, Color{0, 0, 0, th.dark ? 0.34 : 0.14})
		if filled {
			draw_surface(dl, br, 2, SPLIT_BUBBLE_R, th, 0)
		} else {
			edge := lit ? th.text_muted : th.border_strong
			draw_rect(dl, br, i == held ? surface_color(th, 1) : Color{}, SPLIT_BUBBLE_R, edge, 1)
		}
		ink := th^
		if !filled && !lit && !hov && i != held do ink.text = th.text_secondary
		user_bubble_draw_content(dl, br, it.disp, it.disp, nil, 0, br.x + it.dx, br.y + QCHAT_PAD_Y, it.wrap, pt, QCHAT_LH, it.fold, &ink)
	}

	// The word.
	first := -1
	for &q, i in live.queued do if !q.steer && !items[i].edit {
		first = i
		break
	}
	if held >= 0 || first < 0 {
		s.word_on, s.all = false, false
		if own do qchat_watch_shift(false)
		return h, anim || held >= 0
	}
	at_i := first
	on_id := string(s.on[:s.on_n])
	for &q, i in live.queued do if q.id == on_id && !q.steer && !items[i].edit do at_i = i
	word_hov := false
	{ // keep it while the pointer is on the word or crossing to it
		br := Rect{x + w - items[at_i].bw, items[at_i].y, items[at_i].bw, items[at_i].bh}
		zone := Rect{br.x - qc_word_room(loc) - 8, br.y, qc_word_room(loc) + 8, br.h}
		word_hov = !blocked && rect_contains(zone, mx, my)
	}
	if over >= 0 && !live.queued[over].steer {
		at_i, s.left_at = over, 0
		s.on_n = copy(s.on[:], live.queued[over].id)
	} else if word_hov {
		s.left_at = 0
	} else if s.on_n > 0 {
		if s.left_at == 0 do s.left_at = g_app.elapsed_sec
		if g_app.elapsed_sec - s.left_at >= QCHAT_REST_SEC || still {
			s.on_n, at_i = 0, first
		} else {
			anim = true
		}
	}
	waiting := 0
	for &q in live.queued do if !q.steer do waiting += 1
	if !word_hov || waiting < 2 || !comp.busy do s.all = false
	label := tr(loc, !comp.busy ? .Tip_Send : s.all ? .Queue_Steer_All : .Queue_Steer)
	ww := measure_text(label, QCHAT_WORD_PT)
	br := Rect{x + w - items[at_i].bw, items[at_i].y + (at_i < s.slid_n ? s.slides[at_i].sp.value : 0), items[at_i].bw, items[at_i].bh}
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
	draw_text_centered_y(dl, label, to[0] - ww + s.word[0].value, Rect{x, to[1] + y + s.word[1].value - 10, w, 20}, QCHAT_WORD_PT, whov ? th.text : th.text_muted)
	if comp.busy do tip_hov(whov, hit.steer_r, tr(loc, s.all ? .Tip_Steer_All : .Tip_Steer), s.all ? "⇧⌘↵" : at_i == first ? "⌘↵" : "")
	return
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

// Its right-click menu. Kept by id: the agent may take one ahead of it while the menu is open.
@(private = "file", thread_local)
g_qc_menu: struct {
	id: [64]u8,
	n:  int,
}

queue_chat_ctx_at :: proc(app: ^App_State, live: ^Store_Thread, x, y: f32) -> bool {
	if live == nil do return false
	hit := &app.composer_followup_hit
	for r in hit.rows[:hit.row_count] do if rect_contains(r.r, x, y) && r.queue_idx < len(live.queued) {
		g_qc_menu.n = copy(g_qc_menu.id[:], live.queued[r.queue_idx].id)
		return true
	}
	return false
}

queue_chat_ctx_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> int {
	if qchat_find(app_active_store_thread(app), string(g_qc_menu.id[:g_qc_menu.n])) < 0 do return 0
	out[0] = {.Queue_Edit, tr(app.locale, .Tip_Edit), false, 0}
	out[1] = {.Queue_Remove, tr(app.locale, .Tip_Remove), true, 0}
	return 2
}

queue_chat_ctx_run :: proc(app: ^App_State, act: Ctx_Action) {
	live := app_active_store_thread(app)
	id := string(g_qc_menu.id[:g_qc_menu.n])
	i := qchat_find(live, id)
	if i < 0 do return
	if act == .Queue_Edit do queue_chat_edit(app, live, i)
	else do queue_chat_remove(app, live, id)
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
