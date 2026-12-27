package diri

// The composer's box goes to what it answers.
//
// A click on a paragraph, a list item or a block of code in a reply opens the chat there and the box
// travels to it; the line that was clicked stays where it is. Going somewhere else leaves what was
// written as a note in its place. Sending brings every note together as one message, each under the
// words it is about. A waiting message (queue_chat.odin) is edited the same way: the box takes its place.
//
//   Home   at the end of the chat, above the model and permissions
//   Line   under one unit of a reply: message `mi`, unit `unit` (cgo_units)
//   Queue  in a waiting message's place
//
// What is written at a place is an ordinary draft (thread_drafts.odin) whose key carries the place:
// "<thread>\x1f<mi>.<unit>\x1f<the words it is about>". So notes survive a switch of chats and a restart.
// In a split the focused pane's chat does the same, with its own scroll (cgo_scroll, cgo_hold_still).

import "core:fmt"
import "core:math/bits"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

CGO_SEP    :: "\x1f"
CGO_PAD    :: f32(6)  // above and below the box or a note
CGO_DUR    :: f32(0.24)
CGO_DIM    :: f32(0.36)
CGO_NOTE_Y :: f32(13)
CGO_MARGIN :: f32(300) // laid out past the edges of an opened reply, so a paragraph cut by one is whole
CGO_REST   :: f32(0.09) // the pointer rests this long before the words under it light up
CGO_SRC    :: 160 // bytes of the answered words kept
CGO_CARD   :: CQ_TEXT_MAX - 100 // and of a whole card, in the message

Cgo_Kind :: enum {Home, Line, Queue}

Cgo_Place :: struct {
	kind:  Cgo_Kind,
	mi:    int,
	unit:  u64,
	code:  bool, // a block of code
	at:    int, // a whole card: where it starts in the reply's text, from 1
	src:   [CGO_SRC + 4]u8, // Line: its words. Queue: the message's id.
	src_n: int,
}

Cgo_Unit :: struct {
	mi:         int,
	id:         u64, // where it ends, in points from the top of the reply before anything opened
	y0, y1:     f32,
	code:       bool,
	at:         int, // a whole card (Words_Whole)
	x, w:       f32,
	src:        string,
	run0, run1: int,
}

// Room opened under a unit, for the box or a note.
@(private = "file")
Cgo_Gap :: struct {
	place:   Cgo_Place,
	h:       Spring,
	cut:     f32, // from the top of the message's text
	known:   bool,
	y:       f32, // where it is on screen
	shown:   bool, // laid out this frame
	box:     bool,
	note:    bool,
}

@(private = "file")
Cgo :: struct {
	tid:       [64]u8,
	tid_n:     int,
	place:     Cgo_Place,
	gaps:      [24]Cgo_Gap,
	gap_n:     int,
	units:     [512]Cgo_Unit, // laid out this frame, from the top
	unit_n:    int,
	vp:        Rect,
	col_x:     f32,
	col_w:     f32,
	// the box
	box:       Rect, // as last drawn
	box_h:     f32, // as tall as its words need
	dock_y:    f32,
	fly:       Spring, // how far it still is from its place
	fly_from:  f32,
	fly_new:   bool,
	dim:       Spring,
	lit:       [2]f32, // the answered unit, on screen
	edit_y:    f32, // the opened waiting message's place
	see:       bool, // scroll until the box is in view
	settle:    bool, // home again: follow the chat if its end is in view
	walk:      int, // ↑ pressed with nothing above laid out yet
	walk_n:    int,
	// editing a waiting message
	edit_src:  string,
	edit_atts: int,
	edit_drop: bool,
	sending:   bool,
	// pointer
	press:     bool,
	press_x:   f32,
	press_y:   f32,
	hold:      bool, // pressed on the empty box
	drag:      bool,
	grab:      f32,
	hold_y:    f32,
	tap:       bool, // the box is at `place` because its words were clicked: a ⇧ click selects from there
	tap_x:     f32,
	tap_dy:    f32, // below the unit's top
	tap_y:     f32, // in the chat, where it was last laid out
	opened_at: f64, // by a click: a second one selects the word instead
	hov:       Fluid_Hover, // behind the words a click would answer
	hov_mx:    f32,
	hov_my:    f32,
	hov_off:   f32,
	hov_for:   f32, // seconds the pointer has rested
	hov_past:  bool, // the chat went on under a resting pointer: nothing lights until it moves
	comp_h:    f32,
	covered:   bool, // a subagent's page or an earlier step is where the words were (family_zoom.odin, turn_pages.odin)
}

@(private = "file", thread_local)
g_cgo: Cgo

@(thread_local)
g_cgo_motion: bool // tests: travel like the app (they jump by default)

@(private = "file")
cgo_still :: proc() -> bool {
	when ODIN_TEST { return !g_cgo_motion } else { return diri_os_reduce_motion() }
}

cgo_src :: proc(p: ^Cgo_Place) -> string {return string(p.src[:p.src_n])}

// The chat the box is in scrolls here: the sheet's, or the focused pane's in a split.
@(private = "file")
cgo_scroll :: proc(app: ^App_State) -> ^Scroll_Area {return chat_active_scroll(app)} // split_panes.odin

// The chat stops following its end while the box is in it or in the hand. A pane follows by its row's
// `saved_follow` (chat_follow.odin).
@(private = "file")
cgo_hold_still :: proc(app: ^App_State) {
	if split_active_index(app) < 0 {
		app.chat_follow.mode = Chat_Read{}
	} else if app.active_agent >= 0 && app.active_agent < app.agent_count {
		app.agents[app.active_agent].saved_follow = false
	}
}

// The box is home again: the chat follows its end if that end is in view.
@(private = "file")
cgo_follow_again :: proc(app: ^App_State) {
	if split_active_index(app) >= 0 {
		app.chat_follow.pane_settle = true // chat_follow_pane_settle, once the pane is laid out
	} else if _, reading := app.chat_follow.mode.(Chat_Read); reading {
		app.chat_follow.mode = Chat_Settle{}
	}
}
cgo_queue_place :: proc(id: string) -> (p: Cgo_Place) {
	p.kind = .Queue
	p.src_n = copy(p.src[:], id)
	return
}

cgo_away :: proc(app: ^App_State) -> bool {return app == &g_app && g_cgo.place.kind != .Home}
cgo_in_view :: proc(r: Rect) -> bool {return r.y >= g_cgo.vp.y && r.y + r.h <= g_cgo.vp.y + g_cgo.vp.h + 4}
cgo_dragging :: proc() -> bool {return g_cgo.drag}
// The box is drawn on its own, apart from the row under it.
cgo_loose :: proc() -> bool {return g_cgo.place.kind != .Home || g_cgo.drag || g_cgo.fly_new || g_cgo.fly.value != 0}
cgo_box_r :: proc(dock: Rect) -> Rect {return cgo_away(&g_app) ? g_cgo.box : dock}
cgo_box_target_h :: proc() -> f32 {return g_cgo.box_h}
cgo_hover :: proc() -> ^Fluid_Hover {return &g_cgo.hov}
cgo_place :: proc() -> Cgo_Place {return g_cgo.place}
cgo_has_notes :: proc() -> bool {
	for &gp in g_cgo.gaps[:g_cgo.gap_n] do if gp.note do return true
	return false
}
cgo_placeholder :: proc(app: ^App_State, ph: string) -> string {
	if g_cgo.place.kind == .Line do return tr(app.locale, g_cgo.place.code ? .Cgo_About_Code : .Cgo_About)
	return ph
}
// Over the box while it is in the chat: what is under it is not under the pointer.
cgo_covers :: proc(x, y: f32) -> bool {return g_cgo.drag || (cgo_loose() && rect_contains(g_cgo.box, x, y))}

// The box, in the chat, lies over `r`.
cgo_over :: proc(r: Rect) -> bool {
	b := g_cgo.box
	return cgo_away(&g_app) && r.x < b.x + b.w && r.x + r.w > b.x && r.y < b.y + b.h && r.y + r.h > b.y
}

@(private = "file")
cgo_same :: proc(a, b: ^Cgo_Place) -> bool {
	if a.kind != b.kind do return false
	switch a.kind {
	case .Home:  return true
	case .Line:  return a.mi == b.mi && a.unit == b.unit
	case .Queue: return cgo_src(a) == cgo_src(b)
	}
	return false
}

@(private = "file")
cgo_before :: proc(a, b: ^Cgo_Place) -> bool {return a.mi != b.mi ? a.mi < b.mi : a.unit < b.unit}

// ── Draft keys ───────────────────────────────────────────────────────────────

// Called for the chat on screen: its key, with the place the box is at.
cgo_key :: proc(app: ^App_State, k: ^Td_Key) {
	g := &g_cgo
	if !cgo_away(app) || string(k.buf[:k.len]) != string(g.tid[:g.tid_n]) do return
	b: [64]u8
	s := g.place.kind == .Queue ? CGO_SEP + "q" : fmt.bprintf(b[:], CGO_SEP + "%d.%d%s%d" + CGO_SEP, g.place.mi, g.place.unit, g.place.code ? "c" : "b", g.place.at)
	k.len += copy(k.buf[k.len:], s)
	k.len += copy(k.buf[k.len:], cgo_src(&g.place))
}

// A waiting message being edited is not a draft.
cgo_key_is_queue :: proc(key: string) -> bool {
	i := strings.index(key, CGO_SEP)
	return i >= 0 && i + 1 < len(key) && key[i + 1] == 'q'
}

cgo_key_of_thread :: proc(key, tid: string) -> bool {
	return len(tid) > 0 && len(key) > len(tid) + 1 && key[len(tid)] == CGO_SEP[0] && key[:len(tid)] == tid
}

@(private = "file")
cgo_parse :: proc(key, tid: string) -> (p: Cgo_Place, ok: bool) {
	if !cgo_key_of_thread(key, tid) do return
	s := key[len(tid) + 1:]
	if s[0] == 'q' do return
	end := strings.index(s, CGO_SEP)
	dot := strings.index_byte(s, '.')
	if end < 0 || dot < 0 || dot > end do return
	num := s[dot + 1:end]
	if i := strings.index_any(num, "cb"); i >= 0 {
		p.code = num[i] == 'c'
		p.at = strconv.parse_int(num[i + 1:]) or_else 0
		num = num[:i]
	}
	p.mi = strconv.parse_int(s[:dot]) or_return
	p.unit = strconv.parse_u64(num) or_return
	p.src_n = copy(p.src[:], s[end + 1:])
	p.kind = .Line
	return p, true
}

// ── Going there ──────────────────────────────────────────────────────────────

// Moves the box. What it holds stays behind as that place's draft, and the new place's comes in.
cgo_go :: proc(app: ^App_State, to: Cgo_Place) {
	if app != &g_app do return
	g := &g_cgo
	to := to
	if cgo_same(&g.place, &to) do return
	live := app_active_store_thread(app)
	if live == nil do return
	if g.tid_n == 0 do g.tid_n = copy(g.tid[:], live.id)
	if to.kind == .Line do for &gp in g.gaps[:g.gap_n] do if cgo_same(&gp.place, &to) do to = gp.place // the same words, so the same draft
	q := -1
	if to.kind == .Queue {
		q = qchat_find(live, cgo_src(&to))
		if q < 0 do return
	}
	from_home := g.place.kind == .Home
	g.fly_from, g.fly_new = from_home ? g.dock_y : g.box.y, true
	g.place, g.tap = to, false
	g.see, g.settle, g.walk = to.kind != .Home, to.kind == .Home, 0
	if to.kind == .Line do cgo_hold_still(app) // the chat holds still under the hand
	thread_draft_bind(app) // thread_drafts.odin: swaps the words
	if to.kind != .Queue && !g.drag && !cgo_box_empty(app) do g.fly_new, g.fly = false, {} // words were waiting there: that box takes over where it is
	if to.kind == .Queue {
		g.edit_drop = false
		composer_load_prompt(app, strings.clone(prompt_strip_side(live.queued[q].prompt), context.temp_allocator), live.queued[q].attachments[:])
		composer_quotes_absorb(app)
		delete(g.edit_src)
		g.edit_src = strings.clone(cgo_compose(app))
		g.edit_atts = len(app.composer_attachments)
	}
	app.beh.focused_id = ID_COMPOSER_INPUT
	app.words_sel = {}
	if h := composer_desired_height(&app.composer_field, g.col_w, false, len(app.composer_attachments)) - COMPOSER_META_TOTAL; g.col_w > 0 do g.box_h = h
}

// What the box holds, as it would be sent.
@(private = "file")
cgo_compose :: proc(app: ^App_State) -> string {
	composer_inline_sync(app)
	p := composer_inline_export(app, field_str(&app.composer_field))
	p = composer_paste_compose(composer_context_compose(p))
	return g_secret_chips.n > 0 ? composer_secrets_compose(p) : p
}

// The box is leaving a waiting message (thread_draft_leave): what changed is kept in it.
cgo_edit_leave :: proc(app: ^App_State, key: string) {
	if app != &g_app || !cgo_key_is_queue(key) do return
	g := &g_cgo
	if !g.edit_drop {
		i := strings.index(key, CGO_SEP)
		ti := store_find_thread(&app.client.state, key[:i])
		text := strings.trim_space(cgo_compose(app))
		changed := text != strings.trim_space(g.edit_src) || g.edit_atts != len(app.composer_attachments)
		if ti >= 0 && changed && (len(text) > 0 || len(app.composer_attachments) > 0) {
			th := &app.client.state.threads[ti]
			if q := qchat_find(th, key[i + 2:]); q >= 0 {
				_, side := prompt_split_side(th.queued[q].prompt) // what a split showed beside it stays with it
				if len(side) > 0 do text = fmt.tprintf("%s\n\n%s", text, side)
				queued_message_set(&th.queued[q], text, app.composer_attachments[:])
				if daemon_client_connected(&app.client) do _ = daemon_client_edit_queued(&app.client, th.id, th.queued[q].id, text, app.composer_attachments[:])
			}
		}
	}
	composer_secrets_clear()
	delete(g.edit_src)
	g.edit_src, g.edit_drop = "", false
}

// Home, leaving a waiting message as it was.
cgo_escape :: proc(app: ^App_State) -> bool {
	if queue_chat_cancel() do return true
	if !cgo_away(app) do return false
	g_cgo.edit_drop = g_cgo.place.kind == .Queue
	g_cgo.drag, g_cgo.hold = false, false
	cgo_go(app, {})
	return true
}

// ── Sending ──────────────────────────────────────────────────────────────────

@(private = "file")
cgo_box_empty :: proc(app: ^App_State) -> bool {
	return app.composer_field.len == 0 && app.composer_field.marked_len == 0 && len(app.composer_attachments) == 0 && g_paste_chips.n == 0 && g_secret_chips.n == 0
}

// The words at home are the typed answer to a question that is open.
@(private = "file")
cgo_answering :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	return pending_ask_active(&live.pending_ask) && (len(ask_ui_words(app, live)) > 0 || ask_ui_has_composer_atts(app, live))
}

// Enter or ⌘⌫ with nothing left of the waiting message being edited: it is removed.
cgo_remove_emptied :: proc(app: ^App_State, live: ^Store_Thread) -> bool {
	g := &g_cgo
	if app != &g_app || live == nil || g.place.kind != .Queue || !cgo_box_empty(app) || g_cq.n > 0 do return false
	id := strings.clone(cgo_src(&g.place), context.temp_allocator)
	g.edit_drop = true
	cgo_go(app, {})
	queue_chat_remove(app, live, id)
	return true
}

// Enter or the send button. False: an ordinary message, sent the ordinary way.
cgo_enter :: proc(app: ^App_State, live: ^Store_Thread, comp: Composer_Send, mode: Maybe(Followup_Mode)) -> bool {
	if app != &g_app || live == nil do return false
	g := &g_cgo
	if g.place.kind == .Queue {
		if cgo_remove_emptied(app, live) do return true
		id := strings.clone(cgo_src(&g.place), context.temp_allocator)
		cgo_go(app, {})
		if mode == .Steer || !comp.busy do queue_chat_steer(app, live, qchat_find(live, id))
		return true
	}
	if g.place.kind == .Home && (!cgo_has_notes() || cgo_answering(app, live)) do return false // the words answer an open question
	if !daemon_client_connected(&app.client) do return true // the words stay where they are
	if chip_need_stops_send(app, field_str(&app.composer_field)) do return true // and so do they here (chip_need.odin)
	cgo_go(app, {})
	thread_draft_bind(app)
	answer := cgo_answering(app, live)
	if answer do ask_ui_composer_taken(app) // an open question keeps it

	s := &app.thread_drafts
	Part :: struct {place: Cgo_Place, di: int}
	parts := make([dynamic]Part, 0, 8, context.temp_allocator)
	for &e, i in s.d {
		if e.closed do continue
		if p, ok := cgo_parse(e.key, live.id); ok do append(&parts, Part{p, i})
	}
	slice.sort_by(parts[:], proc(a, b: Part) -> bool {
		a, b := a, b
		return cgo_before(&a.place, &b.place)
	})
	if len(parts) == 0 {
		if !cgo_box_empty(app) do submit_prompt(app, field_str(&app.composer_field), false, mode)
		return true
	}
	composer_inline_sync(app)
	home := answer ? "" : strings.clone(composer_inline_export(app, field_str(&app.composer_field)), context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	atts := make([dynamic]string, 0, 8, context.temp_allocator)
	// Each note's numbers come after those of the notes before it. The words it is under need none.
	used :: proc(sb: ^strings.Builder, atts: int) -> int {return atts + int(bits.count_ones(inline_quote_mask(strings.to_string(sb^))))}
	for &p in parts {
		e := &s.d[p.di]
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, "\n\n")
		by := used(&sb, len(atts))
		strings.write_string(&sb, inline_quote_put("", 0, 0, cgo_quote(live, &p.place), 0))
		words, _, _ := thread_draft_words(app, td_key_make(e.key)) // the quotes in it written out
		words = strings.trim_space(inline_refs_shift(words, e.body.atts[:], by))
		if len(words) > 0 do strings.write_string(&sb, "\n\n")
		strings.write_string(&sb, words)
		thread_draft_quotes_drop(app, td_key_make(e.key))
		for a in e.body.atts do append(&atts, strings.clone(a, context.temp_allocator))
	}
	if len(strings.trim_space(home)) > 0 {
		by := used(&sb, len(atts))
		strings.write_string(&sb, "\n\n")
		strings.write_string(&sb, inline_refs_shift(home, app.composer_attachments[:], by))
	}
	for a in app.composer_attachments do append(&atts, strings.clone(a, context.temp_allocator))
	for &p in parts do stash_parts_apply(app, &s.d[p.di].body)
	composer_load_prompt(app, strings.to_string(sb), atts[:])
	thread_draft_drop_places(app, live.id)
	for &gp in g.gaps[:g.gap_n] do gp.note = false
	g.sending = true
	submit_prompt(app, field_str(&app.composer_field), false, mode)
	g.sending = false
	return true
}

// A message written in the chat is on its way: it is never an open question's answer (ask_ui.odin).
cgo_sending :: proc() -> bool {return g_cgo.sending}

// ── Keys ─────────────────────────────────────────────────────────────────────

// Arrows with an empty box walk it through the chat; with ⌥ they move the waiting message being edited.
cgo_arrow :: proc(app: ^App_State, live: ^Store_Thread, ev: Event) -> bool {
	if app != &g_app || live == nil || (ev.key != .Up && ev.key != .Down) do return false
	g := &g_cgo
	up := ev.key == .Up
	if (ev.mods & MOD_ALT) != 0 && g.place.kind == .Queue {
		id := strings.clone(cgo_src(&g.place), context.temp_allocator)
		if i := qchat_find(live, id); i >= 0 {
			queue_chat_move(app, live, id, clamp(i + (up ? -1 : 1), 0, len(live.queued) - 1))
			g.see = true
		}
		return true
	}
	if ev.mods != 0 || g.covered || g.place.kind == .Queue || !cgo_box_empty(app) || g_cq.n > 0 do return false
	if !up && g.place.kind == .Home do return false
	if !cgo_step(app, up ? -1 : 1) && up && cgo_scroll(app).offset > 1 do g.walk, g.walk_n = -1, 12
	return true
}

@(private = "file")
cgo_step :: proc(app: ^App_State, d: int) -> bool {
	g := &g_cgo
	us := cgo_all_units(app)
	if g.place.kind == .Home {
		#reverse for &u in us do if u.y1 <= g.vp.y + g.vp.h {
			cgo_go(app, cgo_unit_place(app, &u))
			return true
		}
		return false
	}
	if d < 0 {
		#reverse for &u in us {
			p := Cgo_Place{kind = .Line, mi = u.mi, unit = u.id}
			if cgo_before(&p, &g.place) {
				cgo_go(app, cgo_unit_place(app, &u))
				return true
			}
		}
		return false
	}
	for &u in us {
		p := Cgo_Place{kind = .Line, mi = u.mi, unit = u.id}
		if cgo_before(&g.place, &p) {
			cgo_go(app, cgo_unit_place(app, &u))
			return true
		}
	}
	cgo_go(app, {})
	return true
}

// ── Pointer ──────────────────────────────────────────────────────────────────

cgo_mouse_down :: proc(app: ^App_State, x, y: f32) { // on the chat's text, after everything that can be clicked there
	if turn_pages_proof_over(x, y) do return
	_, _, _, _, had := words_selection_bounds(&app.words_sel)
	g_cgo.press, g_cgo.press_x, g_cgo.press_y = !had, x, y
}

// Where the click that brought the box here was, in the chat.
cgo_tapped :: proc() -> (x, y_doc: f32, ok: bool) {
	g := &g_cgo
	return g.tap_x, g.tap_y, g.tap && g.place.kind == .Line
}

// A second click means the word, not the paragraph: the box the first one opened goes back.
cgo_double :: proc(app: ^App_State) {
	if g_cgo.opened_at == 0 || app.elapsed_sec - g_cgo.opened_at > 0.6 || !cgo_away(app) || !cgo_box_empty(app) do return
	g_cgo.opened_at = 0
	cgo_go(app, {})
}

// On the empty box: it can be carried to a line.
cgo_hold :: proc(app: ^App_State, dock: Rect, x, y: f32) {
	g := &g_cgo
	if app != &g_app || app_active_store_thread(app) == nil || g.place.kind == .Queue || !cgo_box_empty(app) || g_cq.n > 0 do return
	g.hold, g.drag = true, false
	g.press_x, g.press_y, g.hold_y = x, y, y
	g.grab = y - cgo_box_r(dock).y
}

cgo_mouse_move :: proc(app: ^App_State, x, y: f32) -> bool {
	g := &g_cgo
	if !g.hold do return false
	g.hold_y = y
	if !g.drag && abs(x - g.press_x) + abs(y - g.press_y) > 7 {
		g.drag = true
		cgo_hold_still(app)
	}
	if g.drag do cgo_carry(app)
	return g.drag
}

cgo_mouse_up :: proc(app: ^App_State, live: ^Store_Thread, ev: Event) -> bool {
	g := &g_cgo
	if g.hold {
		was := g.drag
		g.hold, g.drag = false, false
		if was do g.fly.vel, g.see = 0, g.place.kind != .Home
		return was
	}
	if !g.press do return false
	g.press = false
	if live == nil || abs(ev.x - g.press_x) + abs(ev.y - g.press_y) > 4 || ev.mods != 0 do return false
	for &gp in g.gaps[:g.gap_n] do if gp.note && gp.shown && rect_contains(Rect{g.col_x, gp.y, g.col_w, gp.h.value}, ev.x, ev.y) {
		cgo_go(app, gp.place)
		return true
	}
	if ev.x >= g.col_x && ev.x <= g.col_x + g.col_w && g.place.kind != .Queue {
		for &u in cgo_all_units(app) do if ev.y >= u.y0 - 3 && ev.y <= u.y1 + 3 {
			p := cgo_unit_place(app, &u)
			if cgo_same(&p, &g.place) {
				app.beh.focused_id = ID_COMPOSER_INPUT
				return true
			}
			y := ev.y + app.words_wi.scroll_off
			dy := ev.y - u.y0
			cgo_go(app, p)
			g.tap, g.tap_x, g.tap_dy, g.tap_y = true, ev.x, dy, y
			g.opened_at = app.elapsed_sec
			return true
		}
	}
	if cgo_away(app) do cgo_go(app, {})
	return true
}

// The held box opens the chat at the line it is nearest.
@(private = "file")
cgo_carry :: proc(app: ^App_State) {
	g := &g_cgo
	top := g.hold_y - g.grab
	if top > g.dock_y - 30 {
		cgo_go(app, {})
		return
	}
	room: f32
	for &gp in g.gaps[:g.gap_n] do if gp.box do room = gp.h.value
	best: Cgo_Unit
	bd := f32(1e9)
	for &u in cgo_all_units(app) {
		y := u.y1
		p := Cgo_Place{kind = .Line, mi = u.mi, unit = u.id}
		if g.place.kind == .Line && cgo_before(&g.place, &p) do y -= room
		if y < g.vp.y || y > g.vp.y + g.vp.h do continue
		if d := abs(y + CGO_PAD - top); d < bd do best, bd = u, d
	}
	if bd < 1e8 do cgo_go(app, cgo_unit_place(app, &best))
}

// ── Units: what the box can go to ────────────────────────────────────────────

// Of one reply whose text starts at `top`, as it is laid out with nothing open in it.
@(private = "file")
cgo_units :: proc(wi: ^Words_Interact, t: ^Cgo_Text, out: ^[dynamic]Cgo_Unit) {
	seg := t.seg0
	wk := t.whole0
	card :: proc(wi: ^Words_Interact, t: ^Cgo_Text, k: int, out: ^[dynamic]Cgo_Unit) {
		c := &wi.wholes[k]
		append(out, Cgo_Unit{mi = t.mi, y0 = c.r.y, y1 = c.r.y + c.r.h, x = c.r.x, w = c.r.w, code = c.code, at = c.at, src = c.src, run0 = c.run0, run1 = c.run1})
	}
	for i in t.run0 ..< wi.run_count {
		for wk < wi.whole_count && wi.wholes[wk].run1 <= i { // a card with no words in view
			if wi.wholes[wk].run0 == wi.wholes[wk].run1 do card(wi, t, wk, out)
			wk += 1
		}
		r := &wi.runs[i]
		pos := seg
		for seg + 1 < wi.seg_count && wi.segs[seg + 1].run <= i do seg += 1
		if wk < wi.whole_count && i >= wi.wholes[wk].run0 {
			if i == wi.wholes[wk].run0 do card(wi, t, wk, out)
			continue
		}
		if len(out) > 0 && seg == pos && out[len(out) - 1].at == 0 {
			u := &out[len(out) - 1]
			p := &wi.runs[u.run1 - 1]
			mid := r.r.y + r.r.h * 0.5
			same := mid > p.r.y && mid < p.r.y + p.r.h
			wrapped := r.r.y - u.y1 < 1.5 // a paragraph's next line touches it
			if same || r.cont || wrapped {
				u.y0, u.y1, u.run1 = min(u.y0, r.r.y), max(u.y1, r.r.y + r.r.h), i + 1
				continue
			}
		}
		append(out, Cgo_Unit{mi = t.mi, y0 = r.r.y, y1 = r.r.y + r.r.h, run0 = i, run1 = i + 1})
	}
	for k in wk ..< wi.whole_count do if wi.wholes[k].run0 == wi.wholes[k].run1 do card(wi, t, k, out)
	for &u in out {
		u.id = u64(max(0, u.y1 - t.top) + 0.5)
		for &gp in g_cgo.gaps[:g_cgo.gap_n] do if gp.place.mi == t.mi && abs(i64(gp.place.unit) - i64(u.id)) <= 2 do u.id = gp.place.unit // rounding
	}
}

// Which unit a gap belongs under. The chat may have another width than when it was opened, so its words
// decide; right after a click on a paragraph that ran out of view, the whole of it is known only now.
@(private = "file")
cgo_gap_unit :: proc(app: ^App_State, gp: ^Cgo_Gap, us: []Cgo_Unit) -> int {
	best, bd := -1, max(i64)
	if gp.place.at > 0 do for &u, i in us do if u.at == gp.place.at do return i
	for &u, i in us do if u.id == gp.place.unit {
		p := cgo_unit_place(app, &u)
		if cgo_src(&p) == cgo_src(&gp.place) do return i
	}
	for &u, i in us {
		p := cgo_unit_place(app, &u)
		d := abs(i64(u.id) - i64(gp.place.unit))
		if cgo_src(&p) == cgo_src(&gp.place) && d < bd do best, bd = i, d
	}
	if best < 0 && gp.box && !gp.known do for &u, i in us {
		h := i64(u.y1 - u.y0)
		if d := i64(u.id) - i64(gp.place.unit); d >= -2 && d < h do return i
	}
	return best
}

// Every unit of the replies laid out this frame, from the top.
cgo_all_units :: proc(app: ^App_State) -> []Cgo_Unit {return g_cgo.units[:g_cgo.unit_n]}

// With the words it is about, cut short at a word.
cgo_unit_place :: proc(app: ^App_State, u: ^Cgo_Unit) -> (p: Cgo_Place) {
	p = {kind = .Line, mi = u.mi, unit = u.id, code = u.code, at = u.at}
	if len(u.src) > 0 {
		p.src_n = copy(p.src[:], u.src)
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	last: ^Words_Text_Run
	for i in u.run0 ..< u.run1 {
		r := &app.words_wi.runs[i]
		if last != nil && len(r.text) > 0 && strings.builder_len(sb) > 0 {
			apart := r.r.y > last.r.y + last.r.h * 0.5 || r.r.x - (last.r.x + last.r.w) > 2
			if s := strings.to_string(sb); apart && s[len(s) - 1] != ' ' && r.text[0] != ' ' do strings.write_byte(&sb, ' ')
		}
		strings.write_string(&sb, r.text)
		last = r
	}
	s, _ := strings.replace_all(strings.trim_space(strings.to_string(sb)), "\n", " ", context.temp_allocator)
	p.src_n = copy(p.src[:], cgo_short(s))
	return
}

// Cut at a word.
@(private = "file")
cgo_short :: proc(s: string) -> string {
	if len(s) <= CGO_SRC do return s
	n := CGO_SRC
	for n > 0 && !utf8.rune_start(s[n]) do n -= 1
	if sp := strings.last_index_byte(s[:n], ' '); sp > CGO_SRC / 2 do n = sp
	return fmt.tprintf("%s…", strings.trim_right(s[:n], " ,;:"))
}

// How a card begins, its lines or cells on one line.
cgo_begins :: proc(parts: []string) -> string {
	sb := strings.builder_make(0, CGO_SRC * 2, context.temp_allocator)
	for p in parts {
		rest := p
		for w in strings.fields_iterator(&rest) {
			if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, w[:min(len(w), CGO_SRC * 2)])
			if strings.builder_len(sb) > CGO_SRC do return cgo_short(strings.to_string(sb))
		}
	}
	return strings.to_string(sb)
}

// What a message says it answers: the words, or the whole card as it was written.
@(private = "file")
cgo_quote :: proc(live: ^Store_Thread, p: ^Cgo_Place) -> string {
	src := cgo_src(p)
	if p.at > 0 && p.mi < len(live.messages) {
		doc := words_parse(live.messages[p.mi].text, false, context.temp_allocator)
		best: ^Words_Block
		for &b in doc.blocks {
			lines: []string
			#partial switch b.kind {
			case .Code_Fence: lines = doc.code_lines[b.line_start:b.line_start + b.line_count]
			case .Table:      lines = doc.table_cells[b.cell_start:min(len(doc.table_cells), b.cell_start + b.table_rows * b.table_cols)]
			case:             continue
			}
			if b.at + 1 != p.at && cgo_begins(lines) != src do continue
			if best == nil || abs(b.at + 1 - p.at) < abs(best.at + 1 - p.at) do best = &b
		}
		if best != nil do return cgo_card_text(&doc, best)
	}
	return src
}

@(private = "file")
cgo_card_text :: proc(doc: ^Words_Doc, b: ^Words_Block) -> string {
	sb := strings.builder_make(context.temp_allocator)
	if b.kind == .Table {
		for r in 0 ..< b.table_rows {
			if strings.builder_len(sb) > CGO_CARD {
				strings.write_string(&sb, "\n| …")
				break
			}
			if r > 0 do strings.write_byte(&sb, '\n')
			for c in 0 ..< b.table_cols {
				i := b.cell_start + r * b.table_cols + c
				cell, _ := strings.replace_all(i < len(doc.table_cells) ? doc.table_cells[i] : "", "|", "\\|", context.temp_allocator)
				fmt.sbprintf(&sb, "| %s ", cell)
			}
			strings.write_byte(&sb, '|')
			if r == 0 {
				strings.write_byte(&sb, '\n')
				for _ in 0 ..< b.table_cols do strings.write_string(&sb, "|---")
				strings.write_byte(&sb, '|')
			}
		}
		return strings.to_string(sb)
	}
	lines := doc.code_lines[b.line_start:b.line_start + b.line_count]
	fence := "```"
	for l in lines do if strings.contains(l, "```") do fence = "~~~~"
	fmt.sbprintf(&sb, "%s%s\n", fence, b.lang)
	for l in lines {
		if strings.builder_len(sb) + len(l) > CGO_CARD {
			strings.write_string(&sb, "…\n")
			break
		}
		strings.write_string(&sb, l)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, fence)
	return strings.to_string(sb)
}

// ── Each frame ───────────────────────────────────────────────────────────────

// A note's words, without the box around them.
@(private = "file")
cgo_note_text :: proc(app: ^App_State, p: ^Cgo_Place) -> string {
	tid := string(g_cgo.tid[:g_cgo.tid_n])
	for &e in app.thread_drafts.d {
		if q, ok := cgo_parse(e.key, tid); ok && !e.closed && cgo_same(&q, p) {
			s := strings.trim_space(inline_draft_to_runes(e.body.text, e.body.atts[:], e.body.quotes[:]))
			if len(s) > 0 do return s
			return thread_draft_preview(app, td_key_make(e.key))
		}
	}
	return ""
}

// A note with quotes: its words and those blocks, as the box showed them. nil: a note without any.
@(private = "file")
cgo_note_parts :: proc(app: ^App_State, p: ^Cgo_Place) -> []Uq_Part {
	tid := string(g_cgo.tid[:g_cgo.tid_n])
	for &e in app.thread_drafts.d {
		if q, ok := cgo_parse(e.key, tid); !ok || e.closed || !cgo_same(&q, p) do continue
		placed := false
		for q in e.body.quotes do if q.n > 0 do placed = true
		if !placed do return nil
		return uq_parts_of_draft(inline_draft_to_runes(e.body.text, e.body.atts[:], e.body.quotes[:]), e.body.quotes[:])
	}
	return nil
}

@(private = "file")
cgo_gap_for :: proc(p: ^Cgo_Place) -> ^Cgo_Gap {
	g := &g_cgo
	for &gp in g.gaps[:g.gap_n] do if cgo_same(&gp.place, p) do return &gp
	if g.gap_n == len(g.gaps) do return nil
	at := g.gap_n
	for at > 0 && cgo_before(p, &g.gaps[at - 1].place) {
		g.gaps[at] = g.gaps[at - 1]
		at -= 1
	}
	g.gap_n += 1
	g.gaps[at] = {place = p^, y = 1e6}
	return &g.gaps[at]
}

// Before the chat is placed: what is open, how far, and where the chat has to be for the answered line
// to stay still. `on`: one chat on screen with a composer under it.
cgo_frame :: proc(app: ^App_State, live: ^Store_Thread, on: bool, col_x, col_w, dt: f32) -> (anim: bool) {
	if app != &g_app do return
	g := &g_cgo
	tid := live != nil && on ? live.id : ""
	fresh := string(g.tid[:g.tid_n]) != tid[:min(len(tid), len(g.tid))]
	if fresh {
		delete(g.edit_src)
		g^ = {}
		g.tid_n = copy(g.tid[:], tid)
		thread_draft_bind(app)
	}
	g.unit_n = 0
	if len(tid) == 0 do return
	g.col_x, g.col_w = col_x, col_w
	still := cgo_still()
	g.covered = fam_page_on(app) || turn_pages_leafing()
	if g.covered && cgo_away(app) do cgo_go(app, {}) // what was written stays at its line

	if g.place.kind == .Queue && qchat_find(live, cgo_src(&g.place)) < 0 { // the agent took it: changed words are not lost
		text := strings.trim_space(cgo_compose(app))
		keep := text != strings.trim_space(g.edit_src) && len(text) > 0 ? strings.clone(text, context.temp_allocator) : ""
		g.edit_drop = true
		cgo_go(app, {})
		if len(keep) > 0 {
			if app.composer_field.len > 0 do _ = field_append_text(&app.composer_field, "\n\n", true)
			_ = field_append_text(&app.composer_field, keep, true)
		}
	}
	if cgo_away(app) {
		h := composer_desired_height(&app.composer_field, col_w, false, len(app.composer_attachments)) - COMPOSER_META_TOTAL
		if h != g.box_h do g.box_h, g.see = h, true
	}

	for &gp in g.gaps[:g.gap_n] do gp.box, gp.note = false, false
	for &e in app.thread_drafts.d {
		if e.closed || !cgo_key_of_thread(e.key, tid) do continue
		p, ok := cgo_parse(e.key, tid)
		if !ok || cgo_same(&p, &g.place) || p.mi >= len(live.messages) do continue
		gp := cgo_gap_for(&p)
		if gp == nil do break
		gp.note = true
		th: f32
		if parts := cgo_note_parts(app, &p); parts != nil do th = uq_parts_h(parts, composer_text_w(col_w), COMPOSER_FONT_PT, COMPOSER_LINE_H, CQ_BLOCK_H)
		else do _, th = measure_text_wrapped(cgo_note_text(app, &p), composer_text_w(col_w), COMPOSER_FONT_PT, COMPOSER_LINE_H)
		gp.h.target = th + CGO_NOTE_Y * 2 + CGO_PAD * 2
	}
	if g.place.kind == .Line do if gp := cgo_gap_for(&g.place); gp != nil {
		gp.box = true
		gp.h.target = g.box_h + CGO_PAD * 2
	}
	n := 0
	shift: f32
	for i in 0 ..< g.gap_n {
		gp := g.gaps[i]
		if !gp.box && !gp.note do gp.h.target = 0
		was := gp.h.value
		if still || fresh do gp.h = spring_init(gp.h.target)
		else do anim |= spring_step(&gp.h, dt, CGO_DUR, eps = SPRING_EPS_PX)
		// Room above the answered line pushes it: the chat moves the other way.
		above := g.place.kind == .Line ? cgo_before(&gp.place, &g.place) : gp.y < g.vp.y
		if above && !fresh do shift += gp.h.value - was
		if gp.h.value <= 0 && gp.h.target <= 0 do continue
		g.gaps[n] = gp
		n += 1
	}
	if n != g.gap_n || anim do app.chat_h_cache.fast.valid = false
	g.gap_n = n

	// Into view, and no further.
	if g.see && !g.drag {
		top, bottom := f32(1e6), f32(0)
		if g.place.kind == .Line do for &gp in g.gaps[:g.gap_n] do if gp.box && gp.known {
			top, bottom = max(g.lit[0], gp.y - 170), gp.y + CGO_PAD + g.box_h
		}
		if g.place.kind == .Queue && g.edit_y != 0 do top, bottom = g.edit_y, g.edit_y + g.box_h
		if bottom > 0 {
			d: f32
			if over := bottom - (g.vp.y + g.vp.h - 8); over > 0 do d = over
			else if short := g.vp.y + 24 - top; short > 0 do d = -min(short, cgo_scroll(app).offset)
			if abs(d) > 0.5 {
				shift += still ? d : d * min(1, dt * 14)
				anim = true
			} else if !anim {
				g.see = false
			}
		}
	}
	if g.drag || qchat_dragging() { // near an edge the chat comes along
		y := g.drag ? g.hold_y : qchat_pointer_y()
		v: f32
		if y < g.vp.y + 50 do v = -(g.vp.y + 50 - y)
		else if y > g.vp.y + g.vp.h - 30 && y < g.vp.y + g.vp.h + 20 do v = y - g.vp.y - g.vp.h + 30
		if v != 0 {
			shift += v * 12 * dt
			if g.drag do cgo_carry(app)
		}
		anim = true
	}
	if shift != 0 {
		sa := cgo_scroll(app)
		sa.offset = max(0, sa.offset + shift)
		if app.active_agent >= 0 && app.active_agent < app.agent_count do app.agents[app.active_agent].anchor.id = 0
	}
	if g.settle && !anim {
		g.settle = false
		cgo_follow_again(app)
	}
	g.dim.target = cgo_away(app) && !(g.place.kind == .Queue && g.drag) ? 1 : 0
	if still do g.dim = spring_init(g.dim.target)
	else do anim |= spring_step(&g.dim, dt, 0.2)
	return
}

// The dock's height: one quiet line while the box is away.
cgo_dock_h :: proc(app: ^App_State, want: f32) -> f32 {
	if !cgo_away(app) do return want
	return composer_box_h(COMPOSER_LINE_H, composer_btn_h(app.size_tier)) + COMPOSER_META_TOTAL
}

cgo_open :: proc() -> bool {return g_cgo.gap_n > 0}

// Room open inside messages [from, to), for whoever adds up their heights.
cgo_room :: proc(tid: string, from, to: int) -> (h: f32) {
	g := &g_cgo
	if g.gap_n == 0 || tid != string(g.tid[:g.tid_n]) do return
	for &gp in g.gaps[:g.gap_n] do if gp.place.mi >= from && gp.place.mi < to do h += gp.h.value
	return
}

// Runs of message `mi`, laid out closed with its text at `top`: under the room opened in it.
cgo_runs_down :: proc(runs: []Words_Text_Run, mi: int, top: f32) {
	for &r in runs {
		mid := r.r.y + r.r.h * 0.5
		d: f32
		for &gp in g_cgo.gaps[:g_cgo.gap_n] do if gp.place.mi == mi && gp.known && mid >= top + gp.cut do d += gp.h.value
		r.r.y += d
		r.y_doc += d
		r.block.y += d
	}
}

// Message `mi` is out of view, with its text at `y`.
cgo_skip :: proc(mi: int, y: f32) -> (h: f32) {
	for &gp in g_cgo.gaps[:g_cgo.gap_n] do if gp.place.mi == mi {
		gp.y, gp.shown = y + gp.cut + h, false
		h += gp.h.value
	}
	return
}

// ── Opening a reply ──────────────────────────────────────────────────────────

Cgo_Text :: struct {
	mi:                                    int,
	q0:                                    i32,
	run0, seg0, link0, copy0, wrap0, whole0: int,
	clip, vp:                              Rect,
	top, room:                             f32,
	sel:                                   Words_Selection,
}

// Around a reply's text: it is laid out closed, then everything under a gap moves down. `my` and the
// selection come back as they are in the closed text.
cgo_text_begin :: proc(dl: ^Draw_List, wi: ^Words_Interact, sel: ^Words_Selection, mi: int, top, my: f32) -> (t: Cgo_Text, my2: f32) {
	t = {mi = mi, q0 = dl.count, run0 = wi.run_count, seg0 = wi.seg_count, link0 = wi.link_count, copy0 = wi.copy_count, wrap0 = wi.wrap_count, whole0 = wi.whole_count, clip = dl.clip, vp = wi.clip_vp, top = top, sel = sel^}
	my2 = my
	off: f32
	for &gp in g_cgo.gaps[:g_cgo.gap_n] do if gp.place.mi == mi {
		t.room += gp.h.value
		if !gp.known do continue
		y := top + gp.cut + off
		if my >= y do my2 = my < y + gp.h.value ? -1e6 : my2 - gp.h.value
		doc := y + wi.scroll_off
		if sel.ay >= doc do t.sel.ay -= min(gp.h.value, sel.ay - doc)
		if sel.fy >= doc do t.sel.fy -= min(gp.h.value, sel.fy - doc)
		off += gp.h.value
	}
	if t.room > 0 {
		if dl.clip.h > 0 do dl.clip.y, dl.clip.h = dl.clip.y - t.room - CGO_MARGIN, dl.clip.h + t.room + CGO_MARGIN * 2
		if wi.clip_vp.h > 0 do wi.clip_vp.y, wi.clip_vp.h = wi.clip_vp.y - t.room - CGO_MARGIN, wi.clip_vp.h + t.room + CGO_MARGIN * 2
	}
	return
}

// The same words, somewhere else in the reply's layout: what was written about them goes along.
@(private = "file")
cgo_rename :: proc(app: ^App_State, gp: ^Cgo_Gap, to: Cgo_Place) {
	g := &g_cgo
	key :: proc(p: Cgo_Place) -> Td_Key {
		g := &g_cgo
		was := g.place
		defer g.place = was
		g.place = p
		k := td_key_make(string(g.tid[:g.tid_n]))
		cgo_key(&g_app, &k)
		return k
	}
	for &o in g.gaps[:g.gap_n] { // taken
		to := to
		if &o != gp && cgo_same(&o.place, &to) do return
	}
	thread_draft_rename(app, key(gp.place), key(to))
	if cgo_same(&gp.place, &g.place) do g.place = to
	gp.place = to
}

@(private = "file")
Cgo_Cut :: struct {y, h: f32}

@(private = "file")
cgo_down :: proc(cuts: []Cgo_Cut, y: f32) -> (d: f32) {
	for c in cuts do if y >= c.y do d += c.h
	return
}

cgo_text_end :: proc(dl: ^Draw_List, wi: ^Words_Interact, t: ^Cgo_Text, text_h: f32) -> f32 {
	g := &g_cgo
	dl.clip, wi.clip_vp = t.clip, t.vp
	us := make([dynamic]Cgo_Unit, 0, 32, context.temp_allocator)
	cgo_units(wi, t, &us)
	first := g.unit_n
	defer {
		g.unit_n = min(len(g.units), first + len(us))
		copy(g.units[first:g.unit_n], us[:])
	}
	if t.room <= 0 do return 0
	buf: [len(g_cgo.gaps)]Cgo_Cut
	n := 0
	for &gp in g.gaps[:g.gap_n] do if gp.place.mi == t.mi {
		if i := cgo_gap_unit(&g_app, &gp, us[:]); i >= 0 {
			u := &us[i]
			to := cgo_unit_place(&g_app, u)
			if to.at > 0 && to.at == gp.place.at do to.src, to.src_n = gp.place.src, gp.place.src_n // it may still be growing
			if to.unit != gp.place.unit || cgo_src(&to) != cgo_src(&gp.place) do cgo_rename(&g_app, &gp, to)
			cut := u.y1 + 3
			if i + 1 < len(us) && us[i + 1].y0 < cut + 3 do cut = (u.y1 + us[i + 1].y0) * 0.5
			gp.cut, gp.known = cut - t.top, true
		}
		if !gp.known do gp.cut = text_h // its line is out of view, or gone
		off: f32
		for c in buf[:n] do off += c.h
		gp.y, gp.shown = t.top + gp.cut + off, true
		buf[n] = {t.top + gp.cut, gp.h.value}
		n += 1
	}
	cuts := buf[:n]
	for &q in dl.quads[t.q0:dl.count] {
		if q.h > 30 && (q.kind == 0 || q.kind == 2) { // a block around several lines opens with them
			grow := cgo_down(cuts, q.y + q.h) - cgo_down(cuts, q.y)
			q.y += cgo_down(cuts, q.y)
			q.h += grow
		} else {
			q.y += cgo_down(cuts, q.y + q.h * 0.5)
		}
		if q.clip_w > 0 && q.clip_h > 0 {
			y0 := q.clip_y + cgo_down(cuts, q.clip_y)
			y1 := q.clip_y + q.clip_h + cgo_down(cuts, q.clip_y + q.clip_h - 1)
			c := Rect{q.clip_x, y0, q.clip_w, y1 - y0}
			if t.clip.w > 0 && t.clip.h > 0 do c = rect_intersect(c, t.clip)
			q.clip_x, q.clip_y, q.clip_w, q.clip_h = c.x, c.y, c.w, c.h
			if c.w <= 0 || c.h <= 0 do q.w, q.h, q.clip_w, q.clip_h = 0, 0, 1, 1
		}
	}
	for &u in us {
		d := cgo_down(cuts, (u.y0 + u.y1) * 0.5)
		u.y0 += d
		u.y1 += d
	}
	for &r in wi.runs[t.run0:wi.run_count] {
		d := cgo_down(cuts, r.r.y + r.r.h * 0.5)
		r.r.y += d
		r.y_doc += d
		r.block.y += d
	}
	move :: proc(cuts: []Cgo_Cut, vp: Rect, r: ^Rect) {
		r.y += cgo_down(cuts, r.y + r.h * 0.5)
		if vp.h > 0 do r^ = rect_intersect(r^, vp)
	}
	for &l in wi.links[t.link0:wi.link_count] {
		l.image.y += cgo_down(cuts, l.image.y + l.image.h * 0.5)
		move(cuts, t.vp, &l.r)
	}
	for &c in wi.copies[t.copy0:wi.copy_count] {
		c.y_doc += cgo_down(cuts, c.r.y + c.r.h * 0.5)
		move(cuts, t.vp, &c.r)
	}
	for &w in wi.wraps[t.wrap0:wi.wrap_count] do move(cuts, t.vp, &w.r)
	return t.room
}

// ── After the chat is drawn ──────────────────────────────────────────────────

// The rest of the chat steps back, and the notes are drawn where they were written. `q0`: the chat's
// first quad; [k0, k1) are the waiting messages, which keep their ink.
cgo_chat_end :: proc(dl: ^Draw_List, app: ^App_State, vp: Rect, q0, k0, k1: i32, th: ^Theme, mx, my: f32, blocked: bool, dt: f32) -> (anim: bool) {
	g := &g_cgo
	g.vp = vp
	if g.covered { // nor can its lines be pressed
		g.unit_n, g.walk = 0, 0
		for &gp in g.gaps[:g.gap_n] do gp.shown = false
		g.hov.active = false
		return
	}
	if g.walk != 0 { // the line above wasn't laid out; the chat has come down for it
		g.walk_n -= 1
		if cgo_step(app, g.walk) || g.walk_n <= 0 || cgo_scroll(app).offset <= 0 do g.walk = 0
		else do cgo_scroll(app).offset = max(0, cgo_scroll(app).offset - 120)
		anim = true
	}
	us := cgo_all_units(app)
	if g.place.kind == .Line {
		for &u in us do if u.mi == g.place.mi && u.id == g.place.unit {
			g.lit = {u.y0, u.y1}
			g.tap_y = u.y0 + g.tap_dy + app.words_wi.scroll_off
		}
	}
	if k := g.dim.value; k > 0.001 {
		a := 1 - (1 - CGO_DIM) * min(k, 1)
		for i in q0 ..< dl.count {
			if i >= k0 && i < k1 do continue
			q := &dl.quads[i]
			c := q.y + q.h * 0.5
			if g.place.kind == .Line && c >= g.lit[0] - 2 && c <= g.lit[1] + 2 && q.h < g.lit[1] - g.lit[0] + 30 && q.x < g.col_x + g.col_w do continue
			q.a *= a
			q.border_a *= a
		}
	}
	old := clip_push(dl, vp)
	defer dl.clip = old
	for &gp in g.gaps[:g.gap_n] do if gp.note && gp.shown && gp.h.value > CGO_PAD * 2 + 8 {
		r := Rect{g.col_x, gp.y + CGO_PAD, g.col_w, gp.h.value - CGO_PAD * 2}
		hov := !blocked && rect_contains(r, mx, my)
		draw_rect(dl, r, Color{}, COMPOSER_RADIUS, hov ? th.text_muted : th.border_strong, 1)
		in_ := clip_push(dl, r)
		ictx := inline_ctx_set(inline_ctx_make(th))
		if parts := cgo_note_parts(app, &gp.place); parts != nil do _ = uq_parts_draw(dl, parts, r.x + COMPOSER_TEXT_PAD_L, r.y + CGO_NOTE_Y, composer_text_w(g.col_w), COMPOSER_FONT_PT, COMPOSER_LINE_H, th, cap = CQ_BLOCK_H)
		else do _ = draw_text_wrapped(dl, cgo_note_text(app, &gp.place), r.x + COMPOSER_TEXT_PAD_L, r.y + CGO_NOTE_Y, composer_text_w(g.col_w), COMPOSER_FONT_PT, COMPOSER_LINE_H, th.text)
		inline_ctx_restore(ictx)
		dl.clip = in_
	}
	// What a click would answer: a soft patch behind the words. It comes once the pointer rests, so
	// crossing the chat lights nothing, and then glides from line to line.
	off := cgo_scroll(app).offset
	g.hov_for += dt
	if off != g.hov_off { // scrolling: gone, with the text it was behind
		g.hov.y.value += g.hov_off - off
		g.hov.y.target += g.hov_off - off
		g.hov.active, g.hov_past, g.hov_off = false, true, off
	}
	if mx != g.hov_mx || my != g.hov_my do g.hov_mx, g.hov_my, g.hov_for, g.hov_past = mx, my, 0, false
	_, _, _, _, selecting := words_selection_bounds(&app.words_sel)
	patch: Rect
	card := false
	onto := turn_pages_proof_over(mx, my) // a button or a link there does something else
	wi := &app.words_wi
	for &c in wi.copies[:wi.copy_count] do onto |= rect_contains(c.r, mx, my)
	for &c in wi.wraps[:wi.wrap_count] do onto |= rect_contains(c.r, mx, my)
	for &c in wi.links[:wi.link_count] do onto |= rect_contains(c.r, mx, my)
	if !blocked && !onto && !g.hov_past && !g.drag && !selecting && !app.words_sel.dragging && g.place.kind != .Queue && rect_contains(vp, mx, my) && mx >= g.col_x && mx <= g.col_x + g.col_w {
		for &u in us do if my >= u.y0 - 3 && my <= u.y1 + 3 && !(u.mi == g.place.mi && u.id == g.place.unit && g.place.kind == .Line) {
			if u.at > 0 {
				patch, card = {u.x, u.y0, u.w, u.y1 - u.y0}, true
				break
			}
			x0, x1 := f32(1e9), f32(0)
			for &r in app.words_wi.runs[u.run0:u.run1] do x0, x1 = min(x0, r.r.x), max(x1, r.r.x + r.r.w)
			patch = {x0 - 6, u.y0 - 3, x1 - x0 + 12, u.y1 - u.y0 + 6}
			break
		}
	}
	on := patch.w > 0 && (g.hov.active || g.hov_for >= CGO_REST)
	if patch.w > 0 && !on do anim = true
	fluid_hover_target(&g.hov, patch, on)
	if cgo_still() {
		for sp in ([]^Spring{&g.hov.x, &g.hov.y, &g.hov.w, &g.hov.h, &g.hov.opacity}) do sp^ = spring_init(sp.target)
	} else do anim |= fluid_hover_step(&g.hov, dt)
	draw_fluid_hover(dl, &g.hov, th.hover_fill, card || patch.w <= 0 && g.hov.h.value > 80 ? 12 : 8, over = true)
	return
}

// A waiting message being edited: the list leaves this much room for it, and says where.
cgo_edit_of :: proc(id: string) -> (h: f32, on: bool) {
	g := &g_cgo
	if g.place.kind != .Queue || cgo_src(&g.place) != id do return
	return g.box_h, true
}
cgo_edit_at :: proc(y: f32) {g_cgo.edit_y = y}

// Where to draw the box this frame. `dock`: its place at home.
cgo_box_frame :: proc(app: ^App_State, dock: Rect, dt: f32) -> (box: Rect, clip: Rect, anim: bool) {
	g := &g_cgo
	home := Rect{dock.x, dock.y, dock.w, max(0, dock.h - COMPOSER_META_TOTAL)}
	g.dock_y = home.y
	box = home
	switch g.place.kind {
	case .Home:
	case .Line:
		box.h = g.box_h
		for &gp in g.gaps[:g.gap_n] do if gp.box do box.y = gp.y + CGO_PAD
	case .Queue:
		box.y, box.h = g.edit_y, g.box_h
	}
	if g.fly_new {
		g.fly_new = false
		g.fly = {value = g.fly_from - box.y, vel = g.fly.vel}
		if cgo_still() do g.fly = {}
	}
	if g.drag {
		g.fly.value, g.fly.vel = g.hold_y - g.grab - box.y, 0
		anim = true
	} else if g.fly.value != 0 || g.fly.vel != 0 {
		if cgo_still() do g.fly = {}
		else do anim = spring_step(&g.fly, dt, CGO_DUR, eps = SPRING_EPS_PX)
	}
	box.y += g.fly.value
	g.box = box
	// In its place it scrolls with the chat, under the header and the question; on its way it is over them.
	end := g.fly.value != 0 || g.drag ? dock.y + dock.h : g.vp.y + g.vp.h + 10
	clip = Rect{dock.x - 40, g.vp.y, dock.w + 80, max(0, end - g.vp.y)}
	return
}

// What stays at the end of the chat while the box is away: an outline, with what was being written there.
cgo_dock_draw :: proc(dl: ^Draw_List, app: ^App_State, dock: Rect, ph: string, th: ^Theme, mx, my: f32, blocked: bool) {
	r := Rect{dock.x, dock.y, dock.w, max(0, dock.h - COMPOSER_META_TOTAL)}
	hov := !blocked && rect_contains(r, mx, my)
	held := thread_draft_preview(app, td_key_make(string(g_cgo.tid[:g_cgo.tid_n])))
	if len(held) == 0 && ask_dock_pad(app, dock.w) <= 0 do return // there is one box, and it is in the chat
	bg := composer_blur_bg_rgb(th) // the chat runs on under it
	draw_rect(dl, r, Color{bg[0], bg[1], bg[2], 1}, COMPOSER_RADIUS, len(held) > 0 || hov ? th.border_strong : th.border, 1)
	draw_text_ellipsized(dl, len(held) > 0 ? held : ph, r.x + COMPOSER_TEXT_PAD_L, r, r.w - COMPOSER_TEXT_PAD_L * 2, COMPOSER_FONT_PT, len(held) > 0 ? th.text : th.text_muted)
}

// The whole composer around a box: what draws and lays out the box counts the row under it.
cgo_whole :: proc(box: Rect) -> Rect {return Rect{box.x, box.y, box.w, box.h + COMPOSER_META_TOTAL}}

// Before anything else sees the pointer: the box, or a waiting message, may be in the hand.
cgo_event :: proc(app: ^App_State, live: ^Store_Thread, ev: Event) -> bool {
	#partial switch ev.kind {
	case .Mouse_Move:
		if queue_chat_mouse_move(app, live, ev.x, ev.y, ev.mods) || cgo_mouse_move(app, ev.x, ev.y) {
			app.mouse_x, app.mouse_y = ev.x, ev.y
			return true
		}
	case .Mouse_Up: // the rest of the release is everyone's
		if !queue_chat_mouse_up(app, live) do _ = cgo_mouse_up(app, live, ev)
	}
	return false
}
