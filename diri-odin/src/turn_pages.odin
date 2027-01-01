package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

// ── The turn as pages ────────────────────────────────────────────────────────
//
// While an agent works, each step is a page in one fixed place: the file passing by, the code being
// written, the command that runs, the words. The newest lies in front, the ones before it show an edge
// behind it. When the turn ends the pages go away and the last one, the answer, stays where it stood.
//
// The line above them says what the agent does now, once: the page under it has no words of its own, and
// the title bar is quiet while the line is in view. A step with nothing to show brings no page, the one
// before it stays. What is being written or still runs is in the theme's fresh colour (theme_fresh) and
// dries to the text's own. The logo makes one move when the step changes and is otherwise still.
//
// One turn at a time: the last reply of the chat on screen. Splits and the canvas keep the plain log.
// turn_pages_sync reads the reply and moves everything once a frame; measuring and drawing use that.

TP_PAGE_H :: f32(127) // the tallest one nobody opened: five lines and the words under them
TP_FULL_H :: f32(360) // the tallest one that was opened
TP_FOOT_H :: f32(28)  // the words alone, for a step with nothing to show
TP_BODY_Y :: f32(41)  // above and below what a page shows, with its words under it
TP_BARE_Y :: f32(20)  // the same without them: the line above the pages says them
TP_FIT_S  :: 0.25     // a page gets shorter only after this long, so quick steps don't make it jump
TP_OUT    :: f32(14) // a page reaches this far past the text column
TP_R      :: f32(13)
TP_LINE_H :: f32(18)
TP_PT     :: f32(12)
TP_HEAD_H :: WL_HEAD_H
TP_TOP    :: WL_HEAD_H + WL_HEAD_GAP
TP_TEXT_Y :: f32(11) // a page's border and inset: where its text starts
TP_EDGE   :: f32(7)
TP_FLY_S  :: f32(0.38)
TP_FRESH_S :: 0.06    // new words stay in their colour this long
TP_DRY_S   :: 0.55    // and dry in this
TP_WAIT_S  :: 0.6     // a step that has begun gets this long to show something
TP_SAY_S   :: 0.18    // the line's next words come in
TP_PROSE_TAIL :: 4096 // bytes of a thought a closed page wraps

// The finished reply's text starts here below its "Worked for" line, where the last page had it.
TP_DONE_GAP :: TP_TOP + TP_TEXT_Y - WL_HEAD_H

@(private = "file")
TP_TEXT :: 1 << 20 // keys of the pages that are no step
@(private = "file")
TP_THINK :: 1 << 20 + 1

Tp_Phase :: enum u8 {
	Off,
	Live,
	Waiting, // for the person
	Stopped,
	Lost, // the connection to the model
	Done,
}

Tp_Page :: struct {
	key, last: int, // the step it is, and the last of several files read in a row
	at:        int, // of several files, the one it shows
	n:         int,
	shows:     bool, // there is something of it to see besides its name
	kind:      Step_Kind,
	status:    Step_Status,
	run:       bool,
	stuck:     bool, // a failed command stays out until it passes
	start_ms:  i64,
	dur_ms:    i64,
	last_ms:   i64, // how long this command took last time
	add, del:  i32,
	verb:      string,
	what:      string,
	res:       string,
	bad:       bool,
	bare:      bool, // `what` is the command itself
	path:      string,
	tail:      string,
	ask:       bool, // a question put to the person, and what they answered
	media:     []string, // its pictures and videos, at its right edge, and its audio, under its words (step_media.odin)
}

@(private = "file")
Tp_Slot :: struct {
	key:        int,
	seen:       u64,
	x, y, k, o: f32, // moved sideways, below the front page, width, opacity
	ft:         f32, // its words' opacity
	done:       f32, // 1: a finished page's quieter fill
	pic:        f32, // its pictures' opacity
}

Tp_Line :: struct {
	text: string,
	mark: u8, // '+', '-', '$', '#' a file's name, 'q' a question and 'a' its answer, 0 plain
	at:   f64, // it was written while the person watched; 0: it was there
}

Tp_Hit :: struct {
	r:   Rect,
	key: int,
}

Tp_Act :: enum u8 {
	None,
	Resume,
	Try_Now,
}

@(private = "file")
Tp :: struct {
	tid:          [64]u8,
	tid_len:      int,
	mi:           int,
	bound:        bool,
	phase:        Tp_Phase,
	stepped:      bool,
	dt:           f32,
	gen:          u64,
	// What the reply holds, rebuilt when it changed
	arena:        virtual.Arena,
	pages:        [dynamic]Tp_Page,
	pages_key:    u64,
	text_len:     int,
	text_at:      f64, // the words last grew
	text_h:       f32,
	// The front page's inside
	body_arena:   virtual.Arena,
	body:         []Tp_Line,
	body_prose:   string,
	prose_len:    int, // all of it, also what is not shown
	body_lang:    Syn_Lang,
	body_key:     u64,
	body_id:      int,
	body_run:     bool, // it was still running
	fresh:        bool, // these pages were just made: nothing in them is new to the person
	last_seen:    int, // the latest step whose page they saw
	roll_y:       f32,
	roll_at:      f64,
	// What the person does with them
	wide:         bool,
	wide_want:    bool, // the pointer is over the edges
	wide_at:      f64,  // since when, not counting the time it was rushing past
	wide_x:       f32,
	wide_y:       f32,
	rows:         int, // how many are open, the same until they close
	rows_y:       f32, // how far the wheel took them to the older ones
	held:         int, // the pointer is on the open rows: only this many pages for now, so none moves; 0: all
	held_x:       f32,
	held_y:       f32,
	held_at:      f64, // it last moved
	shown:        int, // the pages there are for now
	pin:          int, // a page's key, -1: none
	leaf:         bool, // pages turned sideways: the ones after it are gone for now
	leaf_key:     bool, // by an arrow: the pointer leaving it changes nothing
	inside:       bool,
	full_y:       f32,
	full_max:     f32,
	// Where things are
	front:        int,
	newest:       int, // the key of the page in front when none is picked
	said:         int, // the key of the step the line above says
	young:        bool, // that step has just begun and shows nothing yet
	said_sig:     u64,
	said_at:      f64, // since when; 0: from the start
	line_seen:    bool, // the line is in view
	order:        [16]int, // indices into pages, front first
	order_n:      int,
	slots:        [dynamic]Tp_Slot,
	h, tail:      f32,
	fit_h:        f32, // the height it goes to
	fit_at:       f64, // it last needed all of that
	drawn_h:      f32,
	calm:         f32, // 1: the pile is away (waiting, finished)
	leaf_t:       f32,
	floor_h:      f32,
	floor_hold:   bool, // true while wide/pinned or still settling down from it: don't latch expanded height
	room:         f32,
	// On screen, last drawn
	pile_r:       Rect,
	act_r:        Rect,
	more_r:       Rect, // "Show more", while the pointer is on the card
	answer_r:     Rect,
	act:          Tp_Act,
	hits:         [16]Tp_Hit,
	hit_n:        int,
	// The logo
	ev_sig:       u64,
	turn_at:      f64,
	angle:        Spring,
	dip:          f32,
	hop:          f32,
	hop_up:       bool,
	// A command on its way to the approval card and back
	fly:          f32, // 0..1, going; <0: not
	fly_back:     bool,
	fly_from:     Rect,
	fly_cmd:      [400]u8,
	fly_cmd_n:    int,
	card_r:       Rect,
	was_waiting:  bool,
	// Proof
	proof_key:    int,
	proof_r:      Rect, // the word
	proof_word:   [48]u8,
	proof_word_n: int,
	proof_t:      f32,
	proof_on:     bool,
	proof_at:     f64,
	proof_page:   Rect, // with the way from the word to it
	proof_card:   Rect,
	stop_tid:     [64]u8, // Stop was pressed here for this chat
	stop_n:       int,
	retry:        bool, // Try now: stop, then go on
	moving:       bool,
}

@(private = "file")
g: Tp

// Each chat in a split has pages of its own. `g` is the one being worked on; the others wait here, and
// turn_pages_pick puts a chat's own in `g`'s place. Between frames `g` is the focused chat's.
@(private = "file")
others: [dynamic]^Tp

turn_pages_frame_begin :: proc(dt: f32) {
	begin :: proc(p: ^Tp, dt: f32) {
		p.stepped, p.dt = false, dt
		p.gen += 1
		p.moving = false
	}
	for o in others {
		if !o.stepped do o.bound = false // its chat left the split
		begin(o, dt)
	}
	begin(&g, dt)
	views_moving = false
}

turn_pages_forget :: proc() {
	forget :: proc(p: ^Tp) {
		p.hit_n, p.act = 0, .None
		p.pile_r, p.act_r, p.more_r, p.answer_r, p.proof_page = {}, {}, {}, {}, {}
	}
	for v in views do v.hit_n = 0
	for o in others do forget(o)
	forget(&g)
}

// What follows is about this chat's pages. A chat that has none changes nothing.
turn_pages_pick :: proc(tid: string) {
	if len(tid) == 0 || g.bound && string(g.tid[:g.tid_len]) == tid do return
	for o in others do if o.bound && string(o.tid[:o.tid_len]) == tid {
		swap_big(&g, o)
		return
	}
}

// A pane's chat gets pages of its own; the ones in `g` are kept for theirs.
@(private = "file")
tp_pick_own :: proc(tid: string) {
	turn_pages_pick(tid)
	if !g.bound || string(g.tid[:g.tid_len]) == tid do return
	free: ^Tp
	for o in others do if !o.bound {
		free = o
		break
	}
	if free == nil {
		if cap(others) == 0 do others = make([dynamic]^Tp, 0, MAX_SPLIT_PANES, runtime.heap_allocator())
		free = new(Tp, runtime.heap_allocator())
		append(&others, free)
	}
	free.dt, free.gen, free.stepped, free.moving, free.stop_n, free.retry = g.dt, g.gen, false, false, 0, false
	swap_big(&g, free)
}

turn_pages_hover_pointer :: proc(x, y: f32) -> bool {return g.bound && g.more_r.w > 0 && rect_contains(g.more_r, x, y)}

// An earlier page is in the finished answer's place.
turn_pages_leafing :: proc() -> bool {return g.bound && g.phase == .Done && (g.leaf || g.leaf_t > 0)}

// The finished answer has fully faded away behind a leafed step card.
turn_pages_leaf_hidden :: proc() -> bool {return g.bound && g.phase == .Done && g.leaf && g.leaf_t >= 1}

// The step shown for a word of the answer lies over the chat here.
turn_pages_proof_over :: proc(x, y: f32) -> bool {return g.bound && g.proof_t > 0 && rect_contains(g.proof_card, x, y)}

// The frame after this one is needed.
turn_pages_moving :: proc() -> bool {
	for o in others do if o.bound && o.moving do return true
	return g.bound && g.moving || views_moving
}

// True when `live`'s own turn pages (or its open work-log view) are still animating.
turn_pages_thread_moving :: proc(live: ^Store_Thread) -> bool {
	if live == nil do return false
	if g.bound && string(g.tid[:g.tid_len]) == live.id && g.moving do return true
	for o in others do if o.bound && string(o.tid[:o.tid_len]) == live.id && o.moving do return true
	for v in views do if v.tp.bound && string(v.tp.tid[:v.tp.tid_len]) == live.id && v.moving do return true
	return false
}

tp_say :: proc(loc: Locale, en, es, zh, ja, ko: string) -> string {
	switch loc {
	case .EN: return en
	case .ES: return es
	case .ZH: return zh
	case .JA: return ja
	case .KO: return ko
	}
	return en
}

tp_dur :: proc(secs: int) -> string {
	b := make([]u8, 32, context.temp_allocator)
	return activity_elapsed_label(1, i64(max(0, secs)) + 1, b)
}

// Stop was pressed: what the reply said so far stays, so its text can't tell.
turn_pages_stop_pressed :: proc(tid: string) {
	turn_pages_pick(tid)
	g.stop_n = copy(g.stop_tid[:], tid)
}

// ── Reading the reply ────────────────────────────────────────────────────────

@(private = "file")
tp_is_bound :: proc(live: ^Store_Thread, mi: int) -> bool {
	return g.bound && live != nil && mi == g.mi && live.id == string(g.tid[:g.tid_len])
}

// The chat's own line is on screen and says what its agent does, so the title bar doesn't.
turn_pages_line_seen :: proc(tid: string) -> bool {
	seen :: proc(p: ^Tp, tid: string) -> bool {
		return p.bound && p.line_seen && p.phase != .Off && p.phase != .Done && string(p.tid[:p.tid_len]) == tid
	}
	for o in others do if seen(o, tid) do return true
	return seen(&g, tid)
}

// Whose reply it is, "" when no chat has pages.
turn_pages_owner :: proc() -> string {return g.bound ? string(g.tid[:g.tid_len]) : ""}

// The chat with the focus: the pointer is its own.
@(private = "file")
tp_focused :: proc(app: ^App_State, tid: string) -> bool {
	live := app_active_store_thread(app)
	return live != nil && live.id == tid
}

// The reply is drawn as pages.
turn_pages_on :: proc(live: ^Store_Thread, mi: int) -> bool {
	return tp_is_bound(live, mi) && g.phase != .Off && g.phase != .Done
}

// Any reply's "Worked for" line hides its steps; one without steps has the plain line too.
turn_pages_folds :: proc(m: ^Store_Message) -> bool {
	return !m.from_user && !group_is_block(m) && !m.mention.is_cross_agent
}

turn_pages_head_only :: proc(m: ^Store_Message) -> bool {
	return turn_pages_folds(m) && (m.worked_secs > 0 && len(m.text) > 0 && m.text != STEERED_TEXT || m.text == TURN_STOPPED_TEXT)
}

turn_stopped_word :: proc(loc: Locale) -> string {return tp_say(loc, "Stopped", "Detenido", "已停止", "停止済み", "중단됨")}

// What a finished reply's line says, "" for "Worked for".
turn_pages_head_words :: proc(m: ^Store_Message, loc: Locale) -> string {
	if m.text != TURN_STOPPED_TEXT do return ""
	if m.worked_secs <= 0 do return tp_say(loc, "Stopped", "Detenido", "已停止", "停止済み", "중단됨")
	return fmt.tprintf(tp_say(loc, "Stopped after %s", "Detenido tras %s", "%s 后停止", "%s 後に停止", "%s 후 중단됨"), tp_dur(m.worked_secs))
}

// Where a reply has no line of its own above it (a split, a tagged agent's block, a miniature): the same
// quiet words instead of a reply, for one stopped before it wrote any. Its height; 0 = not such a reply.
TURN_STOPPED_H :: f32(28)
turn_stopped_line :: proc(dl: ^Draw_List, m: ^Store_Message, x, y, w: f32, th: ^Theme, loc: Locale) -> f32 {
	if m.from_user || m.text != TURN_STOPPED_TEXT do return 0
	if dl != nil do draw_text_ellipsized(dl, turn_pages_head_words(m, loc), x, Rect{x, y, w, 20}, w, 13, th.text_secondary, .Regular)
	return TURN_STOPPED_H
}

@(private = "file")
tp_phase_of :: proc(app: ^App_State, live: ^Store_Thread) -> Tp_Phase {
	n := len(live.messages)
	if n == 0 do return .Off
	last := &live.messages[n - 1]
	if !live.running {
		if last.from_user || !turn_pages_folds(last) do return .Off
		if turn_stopped_by_person(live) || live.turn_resume.status == .Paused && !live.turn_resume.dismissed do return .Stopped
		if g.stop_n > 0 && string(g.stop_tid[:g.stop_n]) == live.id do return .Stopped
		if len(live.last_error) > 0 && len(last.steps) > 0 do return .Stopped
		return .Done
	}
	if !last.from_user && group_live_idx(live) != n - 1 do return .Off
	if !last.from_user && !turn_pages_folds(last) do return .Off
	if approval_ui_next(live) != nil do return .Waiting // approvals_ui.odin
	if pending_ask_active(&live.pending_ask) do return .Waiting
	if i, _ := events_find_active_approval_for_thread(app.client.state.pending_approvals[:], live.id); i >= 0 do return .Waiting
	if until, _ := turn_retry_at(live.id); until > 0 do return .Lost
	return .Live
}

@(private = "file")
tp_bind :: proc(live: ^Store_Thread, mi: int) {
	if g.stop_n > 0 && string(g.stop_tid[:g.stop_n]) != live.id || live.running do g.stop_n = 0
	for &s in g.slots do s = {}
	clear(&g.slots)
	clear(&g.pages)
	g.tid_len = copy(g.tid[:], live.id)
	g.mi, g.bound = mi, true
	g.pages_key, g.body_key, g.body_id = 0, 0, -1
	g.wide_want = false
	g.rows, g.rows_y, g.held, g.shown, g.newest = 0, 0, 0, 0, -1
	g.said, g.said_sig, g.said_at, g.last_seen, g.body_run, g.line_seen = -1, 0, 0, -1, false, true
	g.pin, g.leaf, g.leaf_key, g.wide, g.inside = -1, false, false, false, false
	g.full_y, g.leaf_t, g.floor_h, g.floor_hold, g.text_len, g.text_h = 0, 0, 0, false, 0, 0
	g.fly, g.was_waiting = -1, false
	g.proof_key, g.proof_t, g.proof_on = -1, 0, false
	g.angle, g.dip, g.ev_sig, g.hop, g.hop_up, g.turn_at = {}, 0, 0, 0, false, 0
	g.h, g.tail, g.fit_h, g.drawn_h = 0, 0, 0, 0
	g.phase = .Off
}

@(private = "file")
tp_still :: proc() -> bool {return g_marks_still}

// Eases `v` to `to`; keeps frames coming while it moves.
@(private = "file")
tp_ease :: proc(v: ^f32, to: f32, tau: f32 = 0.055, snap: f32 = 0.2) {
	if v^ == to do return
	if tp_still() do v^ = to
	else do v^ += (to - v^) * ease_k(g.dt, tau)
	if abs(v^ - to) < snap do v^ = to
	else do g.moving = true
}

// The pages slide apart for a pointer that comes to the edges, not for one that crosses them on its way
// somewhere else. They close a moment after it leaves, so slipping off for an instant changes nothing.
TP_WIDE_OPEN_S  :: 0.07
TP_WIDE_CLOSE_S :: 0.14
TP_WIDE_SLOW    :: f32(260) // points a second
TP_WIDE_NEAR    :: f32(96)  // this close to the chat's end, opening them goes there
TP_WIDE_PAD     :: f32(40)  // left around the front page and the rows
@(private = "file")
tp_wide_step :: proc(app: ^App_State, vp_h: f32) {
	dx, dy := app.mouse_x - g.wide_x, app.mouse_y - g.wide_y
	g.wide_x, g.wide_y = app.mouse_x, app.mouse_y
	if g.wide_want && !tp_focused(app, turn_pages_owner()) do g.wide_want, g.wide_at = false, g_frame_now // another pane has the pointer now
	if g.wide_want && (app.mouse_x < g.pile_r.x || app.mouse_x > g.pile_r.x + g.pile_r.w) do g.wide_want, g.wide_at = false, g_frame_now // left over the sidebar
	if g.wide_want == g.wide do return
	if g.wide_want && math.sqrt(dx * dx + dy * dy) > TP_WIDE_SLOW * max(g.dt, 0.004) do g.wide_at = g_frame_now
	if g_frame_now - g.wide_at >= (g.wide_want ? TP_WIDE_OPEN_S : TP_WIDE_CLOSE_S) {
		g.wide = g.wide_want
		if g.wide {
			// Scrolled up a little, what opens would be under the composer: go to the end with it.
			cf, sa := &app.chat_follow, chat_active_scroll(app)
			// As many as fit. At the chat's end it goes up to make room for them.
			room := g.room
			if chat_follow_distance(sa.offset, sa.content_h, app.last_chat_vp_h) < TP_WIDE_NEAR do room = max(room, vp_h - TP_TOP - max(g.h, TP_PAGE_H) - TP_WIDE_PAD)
			g.rows = clamp(int(room / TP_FOOT_H), 3, 9)
			if split_active_index(app) >= 0 { // a pane follows by its row's `saved_follow`
				a := &app.agents[app.active_agent]
				if chat_follow_distance(sa.offset, sa.content_h, app.last_chat_vp_h) < TP_WIDE_NEAR do a.saved_follow = true
			} else if _, reading := cf.mode.(Chat_Read); reading && chat_follow_distance(sa.offset, sa.content_h, app.last_chat_vp_h) < TP_WIDE_NEAR do chat_follow_glide(cf, sa, max(0, sa.content_h - app.last_chat_vp_h), true)
		} else {
			g.rows, g.rows_y = 0, 0
		}
		chat_height_ui_rev_bump()
	}
	g.moving = true
}

// While a hand is choosing from the open rows, new pages wait, so that none slides under it. A pointer left
// lying there, in this window or another, holds nothing.
TP_HOLD_S :: 6.0
@(private = "file")
tp_hold :: proc(app: ^App_State, live: ^Store_Thread, off: bool) {
	if app.mouse_x != g.held_x || app.mouse_y != g.held_y do g.held_x, g.held_y, g.held_at = app.mouse_x, app.mouse_y, g_frame_now
	on := !off && tp_on_rows(app.mouse_y) && rect_contains(g.pile_r, app.mouse_x, app.mouse_y)
	if !on || app.beh.overlay_count > 0 || !tp_focused(app, live.id) || g_frame_now - g.held_at > TP_HOLD_S do g.held = 0
	else if g.held == 0 do g.held = len(g.pages)
}

// Once a frame for each chat on screen, before anything of it is measured. `rw` is the reply's width.
// `pane`: one of a split's chats, which have pages side by side.
turn_pages_sync :: proc(app: ^App_State, live: ^Store_Thread, rw, vp_h: f32, sm: Size_Metrics, th: ^Theme, pane := false) {
	if live != nil {
		if pane do tp_pick_own(live.id)
		else do turn_pages_pick(live.id)
	} else if pane {
		return
	}
	if g.stepped do return
	g.stepped = true
	if live == nil || len(live.messages) == 0 {
		g.bound = false
		return
	}
	phase := tp_phase_of(app, live)
	n := len(live.messages)
	mi := live.messages[n - 1].from_user ? n : n - 1
	fresh := false
	if !tp_is_bound(live, mi) {
		tp_bind(live, mi)
		fresh = true
	}
	if pane && !tp_focused(app, live.id) do g.proof_on, g.proof_t, g.inside = false, 0, false // the pointer is another chat's
	was := g.phase
	g.phase, g.fresh = phase, fresh
	if phase == .Off do return
	m: ^Store_Message = mi < n ? &live.messages[mi] : nil
	text := m != nil && m.text != STEERED_TEXT && m.text != TURN_STOPPED_TEXT ? m.text : ""
	if phase == .Lost && m != nil {
		// Something arrived again: the connection is back.
		if sig := tp_event_sig(live, m); sig != g.ev_sig && was == .Lost {
			turn_retry_over()
			g.phase = .Live
		}
	}
	if g.retry && !live.running {
		g.retry = false
		_ = daemon_client_turn_resume_now(&app.client, live.id)
	}

	if len(text) != g.text_len do g.text_len, g.text_at = len(text), g_frame_now
	if phase != .Done || g.leaf || was != .Done do tp_build(live, m, text, app)
	if phase != .Done {
		media := g_media
		g_media = media_chat(live) // its pictures are as tall here as where they are drawn (media_paths.odin)
		g.text_h = len(text) > 0 ? words_layout_or_draw_metal(nil, text, phase == .Live, 0, 0, rw, sm, th, false, "", "", 0, 0, true) : 0
		g_media = media
	}

	// Who stands in front.
	over, wait := phase == .Done, phase == .Waiting
	if g.pin >= 0 && tp_page_at(g.pin) < 0 do g.pin, g.leaf, g.leaf_key = -1, false, false
	if wait && !g.leaf do g.pin, g.leaf_key = -1, false
	if over && g.pin >= 0 && !g.leaf {
		if g.inside || g.leaf_key do g.leaf = true
		else do g.pin, g.leaf_key = -1, false
	}
	if over || wait || g.leaf do g.wide, g.wide_want = false, false
	else do tp_wide_step(app, vp_h)
	if !g.wide do g.rows, g.rows_y = 0, 0
	tp_hold(app, live, phase != .Live)
	np := g.held > 0 ? min(g.held, len(g.pages)) : len(g.pages) // the rest come when the pointer is off the rows
	g.shown = np
	front := over ? np - 1 : tp_now(np)
	tp_say_step(live, over ? -1 : tp_now(len(g.pages)))
	g.young = false
	if front >= 0 && tp_speaks() && !g.pages[front].shows {
		g.young = g.pages[front].run && g_frame_now - g.said_at < TP_WAIT_S
		if g.young do g.moving = true
		prev := tp_page_at(g.newest)
		gone := prev < 0 || !g.pages[prev].shows // a thought goes with its end: the empty page waits in its place
		if !(g.young && gone && g.h > 0) do for front >= 0 && !g.pages[front].shows do front -= 1
	}
	g.newest = front >= 0 ? g.pages[front].key : -1
	if wait && !g.leaf do front = np > 0 && g.pages[np - 1].key == TP_TEXT ? np - 1 : -1
	if over && !g.leaf do front = -1
	if g.pin >= 0 do front = tp_page_at(g.pin)
	g.front = front

	// The order behind it: what still runs or failed, then the finished ones, newest first.
	calm := wait && !g.leaf || over && !g.leaf
	g.order_n = 0
	if front < 0 && !calm do np = 0 // nothing to show yet: no page
	if front >= 0 do tp_order_add(front)
	outs := 0
	if !over && !g.leaf && !g.wide do #reverse for &p, i in g.pages[:np] {
		if i == front || outs >= 4 || tp_untold(&p) || !(p.run || p.stuck || g.pin >= 0 && i == np - 1) do continue
		tp_order_add(i)
		outs += 1
	}
	// Open, they are in the order they happened and stay where they are: a taller page in front takes none away.
	show := g.wide ? g.rows : 3
	g.rows_y = g.wide ? clamp(g.rows_y, 0, f32(max(0, np - 1 - show)) * TP_FOOT_H) : 0
	skip := g.wide ? int(g.rows_y / TP_FOOT_H) : 0
	back := 0
	#reverse for &p, i in g.pages[:np] {
		if back >= show || tp_in_order(i) || g.leaf && i > front || !g.wide && tp_untold(&p) do continue
		if skip > 0 {
			skip -= 1
			continue
		}
		tp_order_add(i)
		back += 1
	}

	want_h: f32 = 0
	fit_held := false
	if front >= 0 {
		f := &g.pages[front]
		if f.key == TP_TEXT && calm {
			want_h = g.text_h + TP_TEXT_Y
		} else {
			want_h = g.young && !f.shows ? g.fit_h : tp_fit_h(live, f, rw, vp_h)
			growing := f.key == TP_TEXT && g_frame_now - g.text_at < TP_FIT_S
			if fresh || g.pin >= 0 || want_h >= g.fit_h || growing do g.fit_at = g_frame_now
			if want_h < g.fit_h && (growing || g_frame_now - g.fit_at < TP_FIT_S && g.pin < 0 && !fresh) {
				want_h = g.fit_h
				fit_held = true
				g.moving = true
			}
		}
	}
	if over && !g.leaf do want_h = g.h
	g.fit_h = want_h
	y: f32 = 0
	for d in 0 ..< g.order_n {
		p := &g.pages[g.order[d]]
		s, made := tp_slot(p.key)
		k, o, ft: f32 = 1, 1, 0
		if d > 0 {
			if d <= outs || g.wide {
				y += TP_FOOT_H
				ft = 1
			} else {
				y += TP_EDGE
				k = 1 - 0.028 * f32(d - outs)
			}
		} else {
			ft = p.key == TP_TEXT || tp_is_said(p) || !tp_footed(p) ? 0 : 1
		}
		if calm do o, ft = d == 0 ? 1 : 0, 0
		ty := calm && d > 0 ? -6 : y
		if calm && d > 0 do k = 0.96
		if made {
			s.y, s.k, s.o, s.ft, s.x = ty, k, o, ft, 0
			s.done = p.run || d == 0 ? 0 : 1
			s.pic = len(p.media) > 0 ? 1 : 0
			if !fresh && !calm {
				s.o = 0
				if d == 0 && !tp_still() do s.y = -7
			}
		}
		tp_ease(&s.y, ty)
		tp_ease(&s.k, k, 0.055, 0.0004)
		tp_ease(&s.o, o, 0.05, 0.01)
		tp_ease(&s.ft, ft, 0.04, 0.01)
		tp_ease(&s.x, 0)
		tp_ease(&s.done, d == 0 || p.run || p.stuck ? 0 : 1, 0.07, 0.01)
		tp_ease(&s.pic, len(p.media) > 0 ? 1 : 0, 0.05, 0.01)
		s.seen = g.gen
	}
	for i := len(g.slots) - 1; i >= 0; i -= 1 {
		s := &g.slots[i]
		if s.seen == g.gen do continue
		at := tp_page_at(s.key)
		if g.leaf && at > front do tp_ease(&s.x, 64)
		else if calm do tp_ease(&s.y, -6)
		tp_ease(&s.o, 0, 0.05, 0.01)
		if s.o == 0 && !(g.leaf && at > front) do unordered_remove(&g.slots, i)
	}
	if calm do y = 0
	if fresh do g.h, g.tail, g.calm = want_h, y, calm ? 1 : 0
	// While live text is the front page, expand immediately so `tp_box.clip` never
	// half-clips newly arrived lines or falsely trips `tail_hidden` in `stream_soft_mask`.
	if front >= 0 && g.pages[front].key == TP_TEXT && want_h > g.h {
		g.h = want_h
	}
	tp_ease(&g.h, want_h)
	tp_ease(&g.tail, y)
	tp_ease(&g.calm, calm ? 1 : 0, 0.065, 0.01)
	tp_ease(&g.leaf_t, over && g.leaf ? 1 : 0, 0.055, 0.01)
	if g.wide || g.pin >= 0 {
		g.floor_hold = true
	} else if g.floor_hold && !fit_held && g.h == want_h && g.tail == y {
		g.floor_hold = false
	}

	tp_fly_step(app, live, was, fresh)
	tp_logo_step(live, m)
	if g.moving do chat_height_ui_rev_bump()
	if phase == .Live || phase == .Lost || phase == .Waiting do idle_label_tick_seconds()
}

// The step the agent is at: the last one, or, once that has ended, one that still runs.
@(private = "file")
tp_now :: proc(np: int) -> int {
	if np == 0 do return -1
	f := &g.pages[np - 1]
	ended := f.key == TP_TEXT ? g_frame_now - g.text_at > 0.5 : !f.run && f.dur_ms + f.start_ms + 500 < live_now_ms()
	if ended do #reverse for &p, i in g.pages[:np] do if p.run do return i
	return np - 1
}

// The line above the pages says the step. Otherwise it says why nothing happens, and the page says it.
@(private = "file")
tp_speaks :: proc() -> bool {return g.phase == .Live}

// Only the line tells of this one: it has no page.
@(private = "file")
tp_untold :: proc(p: ^Tp_Page) -> bool {return tp_speaks() && p.key == g.said && !p.shows}

// A page has its words under it unless the line above says them.
@(private = "file")
tp_footed :: proc(p: ^Tp_Page) -> bool {
	if !tp_speaks() do return true
	if g.young && g.pin < 0 do return false // most steps show something in a moment
	return p.key != g.said || !p.shows
}

// Notes when the line's words change: they come in fresh, and the logo moves.
@(private = "file")
tp_say_step :: proc(live: ^Store_Thread, at: int) {
	g.said = at >= 0 ? g.pages[at].key : -1
	if at < 0 || !tp_speaks() do return
	p := &g.pages[at]
	writes := p.key == TP_TEXT || tp_is_said(p) // the words it was writing became a step's: the same words
	sig := writes ? TP_TEXT : (text_hash(p.what) ~ u64(p.kind)) * 0x100000001b3 ~ u64(p.key == TP_THINK ? 0 : p.key + 1)
	if sig == g.said_sig do return
	first := g.said_sig == 0
	g.said_sig = sig
	if first && g.fresh do return
	g.said_at = g_frame_now
	if tp_still() || first || g_frame_now - g.turn_at < 0.14 do return
	g.turn_at = g_frame_now
	ny_step() // new_year.odin: and the ball in the header
	m: ^Store_Message = g.mi < len(live.messages) ? &live.messages[g.mi] : nil
	g.angle.value -= tp_turn_of(model_spec_by_id(m != nil && len(m.model_id) > 0 ? m.model_id : live.model_id).logo_id) // it looks the same there, so it can start from behind
	g.angle.vel = 0
	g.dip = 1
	g.hop_up = !g.hop_up
}

@(private = "file")
tp_order_add :: proc(i: int) {
	if g.order_n < len(g.order) {
		g.order[g.order_n] = i
		g.order_n += 1
	}
}

@(private = "file")
tp_in_order :: proc(i: int) -> bool {
	for o in g.order[:g.order_n] do if o == i do return true
	return false
}

@(private = "file")
tp_page_at :: proc(key: int) -> int {
	for &p, i in g.pages do if p.key == key do return i
	return -1
}

@(private = "file")
tp_slot :: proc(key: int) -> (s: ^Tp_Slot, made: bool) {
	for &s in g.slots do if s.key == key do return &s, false
	if cap(g.slots) == 0 do g.slots = make([dynamic]Tp_Slot, 0, 32, runtime.heap_allocator())
	append(&g.slots, Tp_Slot{key = key})
	return &g.slots[len(g.slots) - 1], true
}

// Opened, by a click or an arrow, to all that is in it.
@(private = "file")
tp_is_full :: proc() -> bool {
	if g.pin < 0 || g.front < 0 do return false
	p := &g.pages[g.front]
	return p.key == g.pin && !p.run && p.key < TP_TEXT
}

// What the agent said between two steps. Its card is those words, all of them, once.
@(private = "file")
tp_is_said :: proc(p: ^Tp_Page) -> bool {return p.kind == .Narration && p.key != TP_TEXT && !p.ask}

// ── Its pictures ─────────────────────────────────────────────────────────────

// Those that are still there.
@(private = "file")
tp_kept :: proc(p: ^Tp_Page) -> []string {
	out := make([dynamic]string, 0, len(p.media), context.temp_allocator)
	for m in p.media do if _, there := media_path(m); there do append(&out, m)
	return out[:]
}

@(private = "file")
tp_media :: proc(p: ^Tp_Page) -> []string {
	out := make([dynamic]string, 0, len(p.media), context.temp_allocator)
	for m in p.media do if _, there := media_path(m); there && !audio_is(m) do append(&out, m)
	return out[:]
}

@(private = "file")
tp_shows_media :: proc(p: ^Tp_Page) -> bool {
	for m in p.media do if _, there := media_path(m); there && !audio_is(m) do return true
	return false
}

// Its audio, the same way, and whether each needs its name: the step's words say only the one it read.
@(private = "file")
tp_audio :: proc(p: ^Tp_Page) -> (out: []string, named: bool) {
	list := make([dynamic]string, 0, len(p.media), context.temp_allocator)
	for m in p.media do if _, there := media_path(m); there && audio_is(m) do append(&list, m)
	return list[:], len(list) > 1 || p.kind != .Read
}

// What its audio takes at the bottom of a page, with the gap over it. `w`: the width of its text.
@(private = "file")
tp_audio_h :: proc(p: ^Tp_Page, w: f32, full, under: bool) -> f32 {
	if len(p.media) == 0 do return 0
	list, named := tp_audio(p)
	if len(list) == 0 do return 0
	return audio_rows_h(len(list), w, named, full) + (under ? AUD_GAP : 0)
}

// Their place on a page `w` wide and `h` high.
@(private = "file")
tp_strip :: proc(p: ^Tp_Page, w, h: f32, min_h := TP_PAGE_H - 2) -> Step_Strip {
	if len(p.media) == 0 do return {}
	return step_strip(tp_media(p), w - 2, h - 2, min_h)
}

@(private = "file")
tp_media_key :: proc(p: ^Tp_Page) -> u64 {
	return ZOOM_KEY_TOOL | ((text_hash(string(g.tid[:g.tid_len])) ~ u64(g.mi) * 0x9E3779B97F4A7C15 ~ u64(p.key) * 0xC2B2AE3D27D4EB4F) & 0x0FFF_FFFF_FFFF) << 8
}

// What the pictures say when nothing else does, and that one is gone.
@(private = "file")
tp_media_lines :: proc(p: ^Tp_Page, out: ^[dynamic]Tp_Line, a: runtime.Allocator) {
	sizes := len(out) == 0
	gone := 0
	for m in p.media {
		if _, there := media_path(m); !there {
			gone += 1
			continue
		}
		if audio_is(m) do continue
		w, h, known := step_media_size(m)
		if sizes && known do append(out, Tp_Line{text = fmt.aprintf("%d × %d", int(w), int(h), allocator = a)})
	}
	if gone == 0 do return
	loc := g_app.locale
	vid := attachment_is_video(p.media[0])
	audio := false
	for m in p.media do audio ||= audio_is(m)
	switch {
	case gone > 1 && audio: append(out, Tp_Line{text = fmt.aprintf(tp_say(loc, "%d files aren’t there any more", "%d archivos ya no están", "%d 个文件已不存在", "%d 個のファイルはもうありません", "파일 %d개가 더 이상 없습니다"), gone, allocator = a), mark = 'g'})
	case audio:    append(out, Tp_Line{text = tp_say(loc, "The audio isn’t there any more", "El audio ya no está", "音频已不存在", "音声はもうありません", "오디오가 더 이상 없습니다"), mark = 'g'})
	case gone > 1: append(out, Tp_Line{text = fmt.aprintf(tp_say(loc, "%d pictures aren’t there any more", "%d imágenes ya no están", "%d 张图片已不存在", "%d 枚の画像はもうありません", "사진 %d장이 더 이상 없습니다"), gone, allocator = a), mark = 'g'})
	case vid:      append(out, Tp_Line{text = tp_say(loc, "The video isn’t there any more", "El vídeo ya no está", "视频已不存在", "動画はもうありません", "동영상이 더 이상 없습니다"), mark = 'g'})
	case:          append(out, Tp_Line{text = tp_say(loc, "The picture isn’t there any more", "La imagen ya no está", "图片已不存在", "画像はもうありません", "사진이 더 이상 없습니다"), mark = 'g'})
	}
}

// Changes with what tp_media_lines would say, and with the room its pictures take.
@(private = "file")
tp_media_sig :: proc(p: ^Tp_Page) -> (sig: u64) {
	for m in p.media {
		_, there := media_path(m)
		w, h: f32
		known := false
		if !audio_is(m) do w, h, known = step_media_size(m)
		sig = (sig ~ (there ? 1 : 2) ~ (known ? u64(w) << 24 ~ u64(h) << 4 : 0)) * 0x100000001b3 + 1
	}
	return
}

// All of what tp_body read.
@(private = "file")
tp_body_h :: proc(p: ^Tp_Page, w: f32) -> f32 {
	if p.ask do return tp_asked_h(w)
	if len(g.body_prose) == 0 do return f32(len(g.body)) * TP_LINE_H
	buf: [256]Wrapped_Line
	return f32(wrap_text_lines(g.body_prose, w, 13.5, .Regular, buf[:])) * 21
}

// As tall as what it shows. `w`: the width of its text.
@(private = "file")
tp_fit_h :: proc(live: ^Store_Thread, p: ^Tp_Page, w: f32, vp_h: f32 = 0) -> f32 {
	if p.key == TP_TEXT do return g.text_h + 2 * TP_TEXT_Y
	full := tp_is_full()
	tp_body(live, p, full)
	w := w - tp_strip(p, w + 2 * TP_OUT, full ? TP_FULL_H : TP_PAGE_H).used
	ch := tp_body_h(p, w)
	if len(g.body_prose) == 0 && tp_ticks_on(p) {
		_, _, rows := tp_tick_rows(p, w)
		ch += f32(max(1, rows)) * TP_LINE_H // there from the start, for the first second
	}
	if tp_is_said(p) do return ch + 2 * TP_TEXT_Y
	audio := tp_audio_h(p, w, full, ch > 0)
	around := (tp_footed(p) ? TP_BODY_Y : TP_BARE_Y) + audio
	if ch <= 0 && audio <= 0 && !tp_shows_media(p) do return TP_FOOT_H
	room := g.wide ? vp_h - TP_TOP - f32(g.rows) * TP_FOOT_H - TP_WIDE_PAD : vp_h - 160 // the rows stay in view under it
	most := full ? max(TP_PAGE_H, min(TP_FULL_H, room)) + audio : TP_PAGE_H - TP_BODY_Y + around
	if tp_shows_media(p) do return clamp(ch + around, TP_PAGE_H, max(TP_PAGE_H, most))
	return min(ch + around, most)
}

@(private = "file")
tp_event_sig :: proc(live: ^Store_Thread, m: ^Store_Message) -> u64 {
	if m == nil do return 0
	return u64(len(m.asked)) << 40 ~ u64(len(m.steps)) << 48 ~ u64(len(m.text)) << 24 ~ step_meta_hash(m.step_meta[:]) ~ tool_details_version(live.id) * 0x9E3779B97F4A7C15
}

// `done`: all of a finished reply's steps, with what was thought, whatever the chat does now.
@(private = "file")
tp_build :: proc(live: ^Store_Thread, m: ^Store_Message, text: string, app: ^App_State, done := false) {
	loc := app.locale
	running := live.running && !done
	ab: [32]u8
	act, _ := agent_activity_display(app, find_agent_idx_by_id(app, live.id), ab[:])
	steps_n := m != nil ? len(m.steps) : 0
	key := (tp_event_sig(live, m) ~ u64(len(text) > 0 ? 1 : 0) << 1 ~ u64(running ? 1 : 0)) * 0x100000001b3 + u64(loc) + u64(steps_n == 0 ? len(act) : 0)
	if len(text) > 0 do key ~= u64(len(text)) << 24 // the words growing change no page
	if key == g.pages_key do return
	g.pages_key = key
	if cap(g.pages) == 0 {
		g.pages = make([dynamic]Tp_Page, 0, 64, runtime.heap_allocator())
		_ = virtual.arena_init_growing(&g.arena, 64 * 1024)
		_ = virtual.arena_init_growing(&g.body_arena, 64 * 1024)
	}
	clear(&g.pages)
	virtual.arena_free_all(&g.arena)
	a := virtual.arena_allocator(&g.arena)

	steps: []string
	metas: []Step_Meta
	src: []int
	if m != nil && steps_n > 0 {
		steps, metas = subagents_parent_steps_meta(m, live.id, g.mi)
		if sm := sub_slot(subagent_msg_key(live.id, g.mi), false); sm != nil do src = sm.parent_src[:]
	}
	briefs := tool_detail_briefs(live.id, g.mi, steps_n, a)
	names := make([dynamic]string, context.temp_allocator)
	for st, i in steps {
		key := i < len(src) ? src[i] : i
		meta := step_meta_at(steps, metas, i)
		b := key < len(briefs) ? briefs[key] : Tool_Brief{}
		status := meta.status != .Unknown ? meta.status : b.status
		last := i == len(steps) - 1
		run := running && (status == .Running || status == .Unknown && last && len(text) == 0 && meta.kind != .Narration)
		thought := ""
		if meta.kind == .Thinking && !(last && running && len(text) == 0) {
			if !done do continue
			d, _ := tool_detail_get(live.id, g.mi, key)
			thought = strings.trim_space(d.output)
			if nl := strings.index_byte(thought, '\n'); nl > 0 do thought = thought[:nl]
			if len(thought) == 0 && st != "Thinking" && st != "Thought" do thought = st
			if len(thought) == 0 do continue
		}
		p := Tp_Page{
			key = key, last = key, at = key, n = 1, kind = meta.kind, status = status, run = run,
			start_ms = b.started_ms, dur_ms = b.duration_ms, path = b.path, tail = b.tail, media = run ? nil : b.media, // one still being written comes with the step's end
			add = max(meta.add, b.add), del = max(meta.del, b.del),
			shows = b.shows || !run && len(b.media) > 0 || meta.kind == .Narration,
		}
		if len(p.path) == 0 && (meta.kind == .Read || meta.kind == .Edit) {
			if sp := strings.index_byte(st, ' '); sp > 0 do p.path = strings.clone(st[sp + 1:], a)
		}
		if meta.kind == .Read {
			if np := len(g.pages); np > 0 && g.pages[np - 1].kind == .Read && g.pages[np - 1].status != .Failed && status != .Failed {
				q := &g.pages[np - 1]
				if p.shows do q.at, q.shows = key, true // one with nothing to show leaves the one before
				q.last, q.n, q.run, q.status, q.path, q.dur_ms, q.start_ms = key, q.n + 1, run || q.run, status, p.path, p.dur_ms, p.start_ms
				if len(p.media) > 0 do q.media = slice.concatenate([][]string{q.media, p.media}, a)
				append(&names, att_base_name(p.path))
				tp_words_read(q, names[:], running, loc, a)
				continue
			}
			clear(&names)
			append(&names, att_base_name(p.path))
		}
		if p.kind == .Command && (run || status == .Failed) {
			passed: bool
			p.last_ms, passed = tool_command_history(live.id, g.mi, key)
			p.stuck = status == .Failed && !passed
		}
		tp_words(&p, st, b, running, loc, a)
		if len(thought) > 0 do p.verb, p.what = tp_say(loc, "Thought", "Pensado", "思考", "思考", "생각"), strings.clone(thought, a)
		if ask_step_is(st) {
			p.ask, p.run, p.kind, p.res, p.bad, p.shows = true, false, .Other, "", false, true
			p.verb, p.what = "", ask_words_unanswered(loc)
			if ans := ask_step_answer(m, key, a); len(ans) > 0 do p.verb, p.what = ask_words_answered(loc), ans
		}
		if meta.kind == .Read do tp_words_read(&p, names[:], running, loc, a)
		append(&g.pages, p)
	}
	if len(text) > 0 {
		line := text
		if nl := strings.index_byte(line, '\n'); nl > 0 do line = line[:nl]
		append(&g.pages, Tp_Page{key = TP_TEXT, last = TP_TEXT, at = TP_TEXT, shows = true, n = 1, kind = .Narration, what = strings.clone(line, a)})
	} else if len(g.pages) == 0 && running {
		start := live.messages[len(live.messages) - 1].started_at * 1000
		append(&g.pages, Tp_Page{key = TP_THINK, last = TP_THINK, at = TP_THINK, n = 1, kind = .Thinking, run = true, start_ms = start, what = strings.clone(act, a)})
	}
	// Words that a step followed: the page they were on becomes that step's.
	if len(text) == 0 do for &s in g.slots do if s.key == TP_TEXT {
		#reverse for &p in g.pages do if p.kind == .Narration && p.key < TP_TEXT {
			taken := false
			for &o in g.slots do if o.key == p.key do taken = true
			if !taken do s.key = p.key
			break
		}
	}
}

// ── What a step is called ────────────────────────────────────────────────────

@(private = "file")
TP_VERBS := [?][3]string{
	{"run", "Running", "Ran"}, {"check", "Checking", "Checked"}, {"time", "Timing", "Timed"}, {"push", "Pushing", "Pushed"},
	{"build", "Building", "Built"}, {"test", "Testing", "Tested"}, {"install", "Installing", "Installed"}, {"list", "Listing", "Listed"},
	{"find", "Finding", "Found"}, {"show", "Showing", "Showed"}, {"search", "Searching", "Searched"}, {"commit", "Committing", "Committed"},
	{"start", "Starting", "Started"}, {"stop", "Stopping", "Stopped"}, {"fetch", "Fetching", "Fetched"}, {"get", "Getting", "Got"},
	{"read", "Reading", "Read"}, {"view", "Viewing", "Viewed"}, {"count", "Counting", "Counted"}, {"compare", "Comparing", "Compared"},
	{"create", "Creating", "Created"}, {"remove", "Removing", "Removed"}, {"delete", "Deleting", "Deleted"}, {"move", "Moving", "Moved"},
	{"copy", "Copying", "Copied"}, {"format", "Formatting", "Formatted"}, {"lint", "Linting", "Linted"}, {"compile", "Compiling", "Compiled"},
	{"verify", "Verifying", "Verified"}, {"inspect", "Inspecting", "Inspected"}, {"look", "Looking", "Looked"}, {"open", "Opening", "Opened"},
	{"wait", "Waiting", "Waited"}, {"download", "Downloading", "Downloaded"}, {"update", "Updating", "Updated"}, {"apply", "Applying", "Applied"},
	{"print", "Printing", "Printed"}, {"measure", "Measuring", "Measured"}, {"render", "Rendering", "Rendered"}, {"restart", "Restarting", "Restarted"},
	{"clean", "Cleaning", "Cleaned"}, {"merge", "Merging", "Merged"}, {"write", "Writing", "Wrote"}, {"add", "Adding", "Added"},
	{"confirm", "Confirming", "Confirmed"}, {"review", "Reviewing", "Reviewed"}, {"typecheck", "Typechecking", "Typechecked"}, {"generate", "Generating", "Generated"},
	{"kill", "Killing", "Killed"}, {"rebase", "Rebasing", "Rebased"}, {"stage", "Staging", "Staged"}, {"locate", "Locating", "Located"},
	{"see", "Looking at", "Looked at"}, {"reproduce", "Reproducing", "Reproduced"}, {"watch", "Watching", "Watched"}, {"deploy", "Deploying", "Deployed"},
}

@(private = "file")
tp_verb :: proc(word: string, run: bool) -> (string, bool) {
	for v in TP_VERBS do if strings.equal_fold(v[0], word) do return run ? v[1] : v[2], true
	return "", false
}

// "Run the tests and check lint" → "Running" "the tests and checking lint". `verb` is empty when the
// first word isn't one it knows: the description then stands as it is.
tp_describe :: proc(desc: string, run: bool, allocator := context.temp_allocator) -> (verb, rest: string) {
	sp := strings.index_byte(desc, ' ')
	if sp < 0 do return "", desc
	v, ok := tp_verb(desc[:sp], run)
	if !ok do return "", desc
	sb := strings.builder_make(allocator)
	words := strings.split(desc[sp + 1:], " ", context.temp_allocator)
	for w, i in words {
		if i > 0 do strings.write_byte(&sb, ' ')
		joins := i > 0 && (words[i - 1] == "and" || words[i - 1] == "then")
		if c, known := tp_verb(w, run); joins && known && i + 1 < len(words) {
			strings.write_string(&sb, strings.to_lower(c, context.temp_allocator))
		} else {
			strings.write_string(&sb, w)
		}
	}
	return v, strings.to_string(sb)
}

// "42 passed" or "1 of 42 failed" out of a test runner's last lines; "" when there is no such line.
tp_test_result :: proc(tail: string) -> (res: string, bad: bool) {
	passed, failed := -1, -1
	rest := tail
	for ln in strings.split_lines_iterator(&rest) {
		p, f := -1, -1
		num := -1
		for raw in strings.fields(ln, context.temp_allocator) {
			w := strings.trim(raw, ",;.:()|=")
			if n, ok := tp_int(w); ok {
				num = n
				continue
			}
			if num >= 0 && (w == "passed" || w == "passing") do p = num
			if num >= 0 && (w == "failed" || w == "failing" || w == "failures") do f = num
			num = -1
		}
		if p < 0 && f < 0 do continue
		// Jest and Vitest count the files first and the tests last.
		passed, failed = p, f
	}
	if passed < 0 && failed < 0 do return "", false
	if failed > 0 do return fmt.tprintf("%d of %d failed", failed, failed + max(0, passed)), true
	if passed < 0 do return "", false
	return fmt.tprintf("%d passed", passed), false
}

@(private = "file")
tp_int :: proc(s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 9 do return 0, false
	n := 0
	for c in transmute([]u8)s {
		if c == ',' do continue
		if c < '0' || c > '9' do return 0, false
		n = n * 10 + int(c - '0')
	}
	return n, s[0] != ','
}

@(private = "file")
tp_words :: proc(p: ^Tp_Page, label: string, b: Tool_Brief, running: bool, loc: Locale, a: runtime.Allocator) {
	run := p.run || !running && p.status == .Running // stopped halfway: it was still at it
	l := label
	for pre in ([]string{"Failed: ", "Denied: "}) do l = strings.trim_prefix(l, pre)
	file := att_base_name(p.path)
	fails := p.status == .Failed
	switch p.kind {
	case .Read:
	case .Edit:
		wrote := strings.has_prefix(l, "Wrote ")
		switch {
		case strings.has_prefix(l, "Deleted "): p.verb = tp_say(loc, "Deleted", "Eliminado", "已删除", "削除", "삭제됨")
		case strings.has_prefix(l, "Moved "):   p.verb = tp_say(loc, "Moved", "Movido", "已移动", "移動", "이동됨")
		case wrote: p.verb = run ? tp_say(loc, "Writing", "Escribiendo", "正在编写", "書き込み中", "작성 중") : tp_say(loc, "Wrote", "Escrito", "已编写", "書き込み", "작성됨")
		case:       p.verb = run ? tp_say(loc, "Editing", "Editando", "正在编辑", "編集中", "편집 중") : tp_say(loc, "Edited", "Editado", "已编辑", "編集", "편집됨")
		}
		p.what = strings.clone(file, a)
	case .Search:
		p.verb = run ? tp_say(loc, "Searching for", "Buscando", "正在搜索", "検索中", "검색 중") : tp_say(loc, "Searched for", "Buscado", "已搜索", "検索", "검색됨")
		w := b.pattern
		if len(w) == 0 {
			w = l
			for pre in ([]string{"Search ", "Find "}) do w = strings.trim_prefix(w, pre)
		}
		p.what = strings.clone(w, a)
		if !run && !fails && b.out_lines > 0 {
			p.res = b.out_lines == 1 ? tp_say(loc, "1 line", "1 línea", "1 行", "1 行", "1줄") : fmt.aprintf(tp_say(loc, "%d lines", "%d líneas", "%d 行", "%d 行", "%d줄"), b.out_lines, allocator = a)
		}
	case .Web:
		if strings.has_prefix(l, "Web search: ") {
			p.verb = run ? tp_say(loc, "Searching the web for", "Buscando en la web", "正在搜索网页", "Web を検索中", "웹 검색 중") : tp_say(loc, "Searched the web for", "Buscado en la web", "已搜索网页", "Web を検索", "웹 검색됨")
			p.what = strings.clone(l[len("Web search: "):], a)
		} else {
			p.verb = run ? tp_say(loc, "Reading", "Leyendo", "正在阅读", "読み込み中", "읽는 중") : tp_say(loc, "Read", "Leído", "已阅读", "読み込み", "읽음")
			p.what = strings.clone(strings.trim_prefix(l, "Fetch "), a)
		}
	case .Command:
		v, rest := tp_describe(l, run, a)
		p.verb, p.what = v, strings.clone(rest, a)
		p.bare = len(l) > 0 && strings.has_prefix(strings.trim_space(activity_unwrap_shell(b.command)), l[:min(len(l), 24)])
		if p.status == .Denied do p.verb, p.what = ask_words_denied(loc), ask_denied_what(l, a)
		if !run && p.status != .Denied {
			r, bad := tp_test_result(p.tail)
			switch {
			case len(r) > 0 && (bad || !fails): p.res, p.bad = strings.clone(r, a), bad
			case fails && b.exit_code != 0:     p.res, p.bad = fmt.aprintf(tp_say(loc, "exit %d", "salida %d", "退出码 %d", "終了コード %d", "종료 코드 %d"), b.exit_code, allocator = a), true
			case fails:                         p.res, p.bad = tp_say(loc, "failed", "falló", "失败", "失敗", "실패"), true
			case p.dur_ms >= 2000:              p.res = strings.clone(tp_dur(int(p.dur_ms / 1000)), a)
			}
		}
	case .Thinking:
		p.what = tp_say(loc, "Thinking", "Pensando", "正在思考", "思考中", "생각 중")
	case .Narration, .Other, .Unknown:
		p.what = strings.clone(l, a)
	}
	if fails && len(p.res) == 0 do p.res, p.bad = tp_say(loc, "failed", "falló", "失败", "失敗", "실패"), true
	if !running && p.status == .Running && len(p.verb) > 0 do p.verb = strings.concatenate({tp_say(loc, "Stopped ", "Detenido: ", "已停止", "停止: ", "중단: "), strings.to_lower(p.verb, context.temp_allocator)}, a)
}

@(private = "file")
tp_words_read :: proc(p: ^Tp_Page, names: []string, running: bool, loc: Locale, a: runtime.Allocator) {
	n := len(names)
	if n == 0 do return
	p.verb = p.run ? tp_say(loc, "Reading", "Leyendo", "正在读取", "読み込み中", "읽는 중") : tp_say(loc, "Read", "Leído", "已读取", "読み込み", "읽음")
	and := tp_say(loc, " and ", " y ", "和", " と ", " 및 ")
	if p.run || n == 1 {
		p.what = strings.clone(names[n - 1], a)
		if n > 1 do p.res = fmt.aprintf(tp_say(loc, "%d files", "%d archivos", "%d 个文件", "%d 件のファイル", "파일 %d개"), n, allocator = a)
		return
	}
	p.res = ""
	if n > 4 {
		p.what = strings.concatenate({strings.join(names[:3], ", ", context.temp_allocator), fmt.tprintf(tp_say(loc, " and %d more", " y %d más", "等另外 %d 个", " ほか %d 件", " 외 %d개"), n - 3)}, a)
	} else {
		p.what = strings.concatenate({strings.join(names[:n - 1], ", ", context.temp_allocator), and, names[n - 1]}, a)
	}
}

// ── What a page shows ────────────────────────────────────────────────────────

@(private = "file")
TP_FULL_LINES :: 1200

// Claude numbers the lines of a file it reads: "   12→text".
tp_strip_line_no :: proc(ln: string) -> string {
	i := 0
	for i < len(ln) && ln[i] == ' ' do i += 1
	d := i
	for i < len(ln) && ln[i] >= '0' && ln[i] <= '9' do i += 1
	if i == d do return ln
	if strings.has_prefix(ln[i:], "→") do return ln[i + len("→"):]
	if i < len(ln) && ln[i] == '\t' do return ln[i + 1:]
	return ln
}

@(private = "file")
tp_body :: proc(live: ^Store_Thread, p: ^Tp_Page, full: bool) {
	key := (u64(p.key) * 31 + u64(p.at)) * 0x9E3779B97F4A7C15 ~ tool_details_version(live.id) * 0x100000001b3 ~ (full ? 1 : 0) ~ (p.run ? 2 : 0) ~ (p.ask ? g.pages_key : 0) ~ tp_media_sig(p) << 2
	if key == g.body_key do return
	g.body_key = key
	Was :: struct {hash: u64, mark: u8, at: f64}
	was := make([]Was, g.body_id == p.at ? len(g.body) : 0, context.temp_allocator)
	for &w, i in was do w = {text_hash(g.body[i].text), g.body[i].mark, g.body[i].at}
	virtual.arena_free_all(&g.body_arena)
	a := virtual.arena_allocator(&g.body_arena)
	out := make([dynamic]Tp_Line, 0, 64, a)
	g.body_prose, g.body_lang = "", .None
	if p.ask {
		m := &live.messages[g.mi]
		for &q in m.asked do if ask_answers_step(m, &q, p.key) {
			append(&out, Tp_Line{text = strings.clone(q.question, a), mark = 'q'})
			ans := q.answer
			if len(q.attachments) > 0 && (len(ans) == 0 || text_only_atts(ans, q.attachments[:])) do ans = ""
			if len(ans) > 0 do append(&out, Tp_Line{text = strings.clone(ans, a), mark = 'a'})
			for ap in q.attachments do append(&out, Tp_Line{text = strings.clone(att_base_name(ap), a), mark = 'a'})
		}
		g.body, g.body_id = out[:], p.at
		return
	}
	d, _ := tool_detail_get(live.id, g.mi, p.at)
	split :: proc(out: ^[dynamic]Tp_Line, text: string, cap_n: int, strip: bool, a: runtime.Allocator) {
		rest := strings.trim_right_space(text)
		for ln in strings.split_lines_iterator(&rest) {
			if len(out) >= cap_n do return
			l := strip ? tp_strip_line_no(ln) : ln
			clean, _ := strings.replace_all(l[:min(len(l), 400)], "\t", "    ", a)
			append(out, Tp_Line{text = strings.clone(clean, a)})
		}
	}
	#partial switch p.kind {
	case .Read:
		g.body_lang = syn_lang_for_path(len(d.file_path) > 0 ? d.file_path : p.path)
		if full {
			for k in p.key ..= p.last {
				dk, ok := tool_detail_get(live.id, g.mi, k)
				if !ok || dk.kind != .Read do continue
				note := len(step_media_shown(dk)) > 0 && step_media_is_note(dk.output)
				if p.n > 1 && !(note && audio_is(dk.file_path)) do append(&out, Tp_Line{text = strings.clone(att_base_name(dk.file_path), a), mark = '#'})
				if !note do split(&out, dk.output, TP_FULL_LINES, true, a)
			}
		} else if len(p.media) == 0 || !step_media_is_note(d.output) {
			split(&out, d.output, 90, true, a)
		}
	case .Edit:
		g.body_lang = syn_lang_for_path(p.path)
		if p.run || len(d.old_text) == 0 && len(d.diff_text) == 0 {
			old := make(map[string]bool, context.temp_allocator)
			rest := d.old_text
			for ln in strings.split_lines_iterator(&rest) do old[ln] = true
			lines := strings.split_lines(d.new_text, context.temp_allocator)
			from := full ? 0 : max(0, len(lines) - 12)
			for ln in lines[from:] do append(&out, Tp_Line{text = strings.clone(ln, a), mark = old[ln] ? ' ' : '+'})
		} else {
			dl := tool_build_diff_lines(d.old_text, d.new_text, d.diff_text)
			if !full { // ends on the last changed line
				e := len(dl)
				for e > 0 && dl[e - 1].kind != .Add && dl[e - 1].kind != .Del do e -= 1
				if e > 0 do dl = dl[max(0, e - 12):e]
			}
			for ln in dl {
				if ln.kind == .Hunk do continue
				append(&out, Tp_Line{text = strings.clone(ln.text, a), mark = ln.kind == .Add ? '+' : ln.kind == .Del ? '-' : ' '})
			}
		}
	case .Thinking, .Narration:
		said := d.output
		g.prose_len = len(said)
		if len(said) > TP_PROSE_TAIL { // the page shows the end of a long thought; wrapping all of it would stop short of the end
			said = said[len(said) - TP_PROSE_TAIL:]
			if sp := strings.index_byte(said, ' '); sp >= 0 do said = said[sp + 1:]
		}
		g.body_prose = strings.clone(len(said) > 0 || p.kind == .Thinking ? said : p.what, a)
		if full do g.body_prose = strings.clone(len(d.output) > 0 ? d.output : p.what, a)
	case:
		cmd := activity_unwrap_shell(d.command)
		if p.kind == .Search && len(d.pattern) > 0 do cmd = d.pattern
		if p.kind == .Web do cmd = len(d.url) > 0 ? d.url : d.pattern
		mark: u8 = p.kind == .Command ? '$' : '>'
		cl := strings.trim_space(cmd)
		if full {
			wl: [64]Wrapped_Line
			rest := cl
			first := true
			for ln in strings.split_lines_iterator(&rest) {
				n := wrap_text_lines(ln, max(120, g.pile_r.w - 2 * TP_OUT - 14 - tp_strip(p, g.pile_r.w, TP_FULL_H, TO_MEDIA_H).used), TP_PT, .Mono, wl[:])
				for w in wl[:n] {
					append(&out, Tp_Line{text = strings.clone(strings.trim_space(ln[w.start:w.end]), a), mark = first ? mark : '.'})
					first = false
				}
			}
			split(&out, d.output, TP_FULL_LINES, false, a)
		} else {
			one := cl
			if nl := strings.index_byte(one, '\n'); nl > 0 do one = one[:nl]
			if len(one) > 0 do append(&out, Tp_Line{text = strings.clone(one[:min(len(one), 300)], a), mark = mark})
			o := strings.trim_right_space(p.tail)
			tail := make([dynamic]Tp_Line, context.temp_allocator)
			split(&tail, o, 400, false, a)
			for t in tail[max(0, len(tail) - 3):] do append(&out, t)
		}
	}
	// When each line was written: the ones that were there keep their time. A file it only reads is not its writing.
	watched := tp_speaks() && !g.fresh && g.pin < 0 && p.key == g.said && (g.body_id == p.at || p.at > g.last_seen)
	if p.kind == .Edit && !p.run && g.body_run && g.body_id == p.at do watched = false // now the same lines as a change
	from := 0
	for &ln in out {
		if p.kind == .Read || ln.mark == '-' || p.kind == .Edit && ln.mark != '+' do continue
		if ln.mark == '$' || ln.mark == '>' || ln.mark == '.' {
			if !p.run && g.body_run && len(was) > 0 && g.pin < 0 do ln.at = g_frame_now // it ran until now
			else if len(was) > 0 && !p.run do ln.at = was[0].at
			continue
		}
		hash, found := text_hash(ln.text), false
		for w, i in was[from:] do if w.hash == hash && w.mark == ln.mark {
			ln.at, found, from = w.at, true, from + i + 1
			break
		}
		if !found && watched do ln.at = g_frame_now
	}
	g.body_run = p.run
	if g.pin < 0 do g.last_seen = max(g.last_seen, p.at)
	tp_media_lines(p, &out, a)
	g.body = out[:]
	if id := p.at; id != g.body_id {
		// The next file takes the last one's place with a nudge.
		if g.body_id >= 0 && p.n > 1 && !tp_still() do for &s in g.slots do if s.key == p.key do s.y = -5
		g.body_id, g.roll_y, g.roll_at = id, 0, g_frame_now
		if !full do g.full_y = 0
	} else if p.kind == .Read && len(g.body) > 0 && g.roll_at == 0 {
		g.roll_at = g_frame_now
	}
}

// ── Height ───────────────────────────────────────────────────────────────────

turn_pages_h :: proc() -> f32 {
	return TP_TOP + g.h + g.tail + (g.phase == .Waiting ? 0 : 10)
}

// The whole reply's height: it never gets shorter under the person while it is the last thing in the
// chat, so nothing they read moves. `after`: something else is drawn below it.
turn_pages_floor :: proc(app: ^App_State, live: ^Store_Thread, mi: int, total: f32) -> f32 {
	if !tp_is_bound(live, mi) || g.phase == .Off do return total
	if g.phase == .Done && g.leaf_t == 0 && mi < len(live.messages) && len(live.messages[mi].steps) == 0 && !turn_pages_head_only(&live.messages[mi]) {
		return total
	}
	if len(live.last_error) > 0 || limit_banner_h(live) > 0 || turn_resume_banner_shown(live) || len(live.setup_cards) > 0 {
		g.floor_h = 0
		return total
	}
	pile := TP_TOP + (g.leaf_t > 0 ? max(TP_PAGE_H, g.h) : TP_PAGE_H) + 3 * TP_EDGE + 24 + 14
	if g.phase != .Done && g.pin < 0 && !g.wide && !g.floor_hold do g.floor_h = max(g.floor_h, total)
	// While the turn is live, hold the height across step transitions (including concurrent running
	// rows) so text above the card never bounces; once finished, clamp so a short answer leaves no hole.
	cap_h := g.phase == .Done ? max(pile, total + 40) : max(pile + 4 * TP_FOOT_H, total + 40)
	want := min(g.floor_h, cap_h)
	if g.leaf_t > 0 do want = max(want, pile)
	return max(total, want)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

Tp_Text_Box :: struct {
	on:   bool, // draw the words here
	y:    f32,
	clip: Rect,
}

@(private = "file")
tp_rgba :: proc(c: Color, a: f32) -> Color {return {c[0], c[1], c[2], c[3] * a}}

turn_pages_mark :: proc(th: ^Theme) -> Reply_Mark {
	m := Reply_Mark{scale = 1 - 0.18 * g.dip, angle = g.angle.value, hop = g.hop}
	#partial switch g.phase {
	case .Waiting:       m.tinted, m.tint = true, th.status_waiting
	case .Stopped, .Lost: m.tinted, m.tint = true, th.text_muted
	}
	if abs(m.angle) < 0.002 do m.angle = 0
	return m
}

@(private = "file")
tp_turn_of :: proc(logo: Logo_Kind) -> f32 {
	#partial switch logo { // one notch, after which the logo looks the same
	case .Claude: return math.PI / 6
	case .Codex:  return math.PI / 3
	case .Gemini: return math.PI / 2
	}
	return 0
}

@(private = "file")
tp_logo_step :: proc(live: ^Store_Thread, m: ^Store_Message) {
	g.ev_sig = tp_event_sig(live, m)
	if g.phase != .Live do g.hop_up = false
	tp_ease(&g.hop, g.hop_up ? 1 : 0, 0.07, 0.01)
	if tp_still() do return
	if spring_step(&g.angle, g.dt, 0.34, 0.2, 0.004) do g.moving = true
	if g.dip > 0 do tp_ease(&g.dip, 0, 0.07, 0.02)
}

turn_pages_head :: proc(app: ^App_State, live: ^Store_Thread, loc: Locale) -> (string, Tp_Act) {
	m: ^Store_Message = g.mi < len(live.messages) ? &live.messages[g.mi] : nil
	start := live.messages[len(live.messages) - 1].started_at
	secs := start > 0 ? int(max(1, diri_now_unix() - start)) : 0
	#partial switch g.phase {
	case .Waiting:
		return tp_say(loc, "Waiting for you", "Esperando tu respuesta", "等你回应", "あなたの応答待ち", "응답 대기 중"), .None
	case .Lost:
		until, _ := turn_retry_at(live.id)
		in_s := int((until - live_now_ms() + 999) / 1000)
		if g.retry || in_s <= 0 do return tp_say(loc, "Connection lost. Trying again…", "Sin conexión. Reintentando…", "连接已断开，正在重试…", "接続が切れました。再接続中…", "연결이 끊어졌습니다. 다시 시도 중…"), .None
		return fmt.tprintf(tp_say(loc, "Connection lost. Trying again in %s.", "Sin conexión. Nuevo intento en %s.", "连接已断开，%s 后重试。", "接続が切れました。%s 後に再試行します。", "연결이 끊어졌습니다. %s 후 다시 시도합니다."), tp_dur(in_s)), .Try_Now
	case .Stopped:
		act := len(live.last_error) == 0 && live.turn_resume.status != .Paused ? Tp_Act.Resume : .None
		if len(live.last_error) == 0 && live.turn_resume.status == .Paused && !live.turn_resume.dismissed do return turn_resume_banner_text(loc, &live.turn_resume), .Resume
		w := m != nil ? m.worked_secs : 0
		if w <= 0 do return tp_say(loc, "Stopped", "Detenido", "已停止", "停止済み", "중단됨"), act
		return fmt.tprintf(tp_say(loc, "Stopped after %s", "Detenido tras %s", "%s 后停止", "%s 後に停止", "%s 후 중단됨"), tp_dur(w)), act
	}
	at := tp_page_at(g.said)
	return at < 0 ? tr(loc, .Activity_Thinking) : tp_step_words(&g.pages[at], loc), .None
}

// How long the turn has taken, at the line's end: "6m 5s".
turn_pages_total :: proc(live: ^Store_Thread, loc: Locale) -> string {
	start := live.messages[len(live.messages) - 1].started_at
	total := start > 0 ? tp_dur(int(max(1, diri_now_unix() - start))) : ""
	again := turn_resume_head_words(loc, live) // turn_resume.odin
	if len(again) == 0 || len(total) == 0 do return len(again) > 0 ? again : total
	return fmt.tprintf("%s · %s", again, total)
}

// "Editing tile_cache.go". A command the agent gave no description is named by itself.
@(private = "file")
tp_step_words :: proc(p: ^Tp_Page, loc: Locale) -> string {
	if p.key == TP_TEXT || tp_is_said(p) do return tr(loc, .Activity_Writing)
	verb := p.verb
	if len(verb) == 0 && p.bare do verb = p.run ? tp_say(loc, "Running", "Ejecutando", "正在运行", "実行中", "실행 중") : tp_say(loc, "Ran", "Ejecutado", "已运行", "実行", "실행됨")
	if len(verb) == 0 || len(p.what) == 0 do return len(verb) > 0 ? verb : p.what
	return fmt.tprintf("%s %s", verb, p.what)
}

// The line while the agent works: the step, what it has come to, and the time the turn has taken.
@(private = "file")
tp_draw_line :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, head: string, r: Rect, pt: f32, th: ^Theme) {
	total := turn_pages_total(live, app.locale)
	right := r.x + r.w
	if len(total) > 0 {
		tw := measure_text(total, pt, .Tabular)
		draw_text_centered_y(dl, total, right - tw, r, pt, th.text_muted, .Tabular)
		right -= tw + 16
	}
	at := tp_page_at(g.said)
	res: Tp_Result
	if at >= 0 do res = tp_result(&g.pages[at], app.locale, pt)
	p: ^Tp_Page = at >= 0 ? &g.pages[at] : nil
	if p != nil && p.kind == .Thinking {
		start := live.messages[len(live.messages) - 1].started_at
		if p.start_ms / 1000 - start < 2 do res = {} // the turn's own time is there already
	}
	if res.w > 0 && right - r.x - res.w < 140 do res = {} // the step's name goes first
	q0 := dl.count
	w := min(max(0, right - r.x - res.w), measure_text(head, pt) + 1)
	draw_text_ellipsized(dl, head, r.x, r, w, pt, th.text)
	if g.said_at > 0 {
		tp_tint(dl, q0, theme_fresh(th), tp_wet(g.said_at))
		if t := f32((g_frame_now - g.said_at) / TP_SAY_S); t < 1 && !tp_still() {
			k := (1 - t) * (1 - t) * (1 - t)
			for &q in dl.quads[q0:dl.count] do q.a, q.y = q.a * (1 - k), q.y + 3 * k
			g.moving = true
		}
	}
	tp_draw_result(dl, res, r.x + w, r, pt, p != nil && p.bad, th.text_muted, th)
}

// How fresh a word is that was written at `at`: 1, then drying to 0.
@(private = "file")
tp_wet :: proc(at: f64) -> f32 {
	if at <= 0 do return 0
	t := clamp(f32((g_frame_now - at - TP_FRESH_S) / TP_DRY_S), 0, 1)
	if t >= 1 do return 0
	g.moving = true
	return 1 - t * t * (3 - 2 * t)
}

@(private = "file")
tp_tint :: proc(dl: ^Draw_List, q0: i32, c: Color, k: f32) {
	if k <= 0 do return
	for &q in dl.quads[q0:dl.count] do if q.kind > 0.5 && q.kind < 1.5 && !ink_is_edge(dl, q) {
		q.r, q.g, q.b = q.r + (c[0] - q.r) * k, q.g + (c[1] - q.g) * k, q.b + (c[2] - q.b) * k
	}
}

// The line and the pages. The words of the front page are the caller's to draw, in `box`.
turn_pages_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> (box: Tp_Text_Box) {
	loc := app.locale
	hpt := wl_spec(app.size_tier).a_pt + 0.5
	head, act := turn_pages_head(app, live, loc)
	hr := Rect{x, y, w, TP_HEAD_H}
	hw := min(measure_text(head, hpt), w - (act != .None ? 110 : 0))
	p_th := blades_panel_theme(th)
	b_th := blades_box_theme(th)
	if tp_speaks() do tp_draw_line(dl, app, live, head, hr, hpt, &p_th)
	else do draw_text_ellipsized(dl, head, x, hr, hw + 1, hpt, p_th.text_secondary)
	if seen := y >= vp.y - 4 && y + TP_HEAD_H <= vp.y + vp.h + 4; seen != g.line_seen {
		g.line_seen = seen
		g.moving = true // the title bar changes with it
	}
	g.act = act
	if act != .None {
		lbl := act == .Resume ? tp_say(loc, "Resume", "Continuar", "继续", "再開", "재개") : tp_say(loc, "Try now", "Reintentar", "立即重试", "今すぐ再試行", "지금 다시 시도")
		g.act_r = Rect{x + hw + 10, y + 1, measure_text(lbl, size_metrics(.Compact).body_pt, .Medium) + 24, 24}
		hov := !blocked && rect_contains(g.act_r, mx, my) && rect_contains(vp, mx, my)
		draw_ff_button(dl, g.act_r, lbl, .Outline, &b_th, .Compact, hov, false, false)
	}
	tp_draw_pile(dl, app, live, x, y + TP_TOP, w, vp, &b_th, mx, my, blocked)
	if g.front >= 0 && g.pages[g.front].key == TP_TEXT {
		box.on = true
		box.y = y + TP_TOP + TP_TEXT_Y
		box.clip = Rect{x - TP_OUT - 4, y + TP_TOP, w + 2 * TP_OUT + 8, g.calm > 0.5 ? g.text_h + 40 : max(1, g.h - 1)}
	}
	return
}

// What is left of the pile while the answer takes its place, under the words.
turn_pages_draw_leaving :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, vp: Rect, th: ^Theme) {
	if g.calm >= 1 && !g.leaf && g.leaf_t == 0 || len(g.slots) == 0 && g.calm >= 1 do return
	if g.leaf_t > 0 do return // turn_pages_draw_leaf, over them
	k := 1 - g.calm
	if k <= 0.01 do return
	r := Rect{x - TP_OUT, y + TP_TOP, w + 2 * TP_OUT, g.h}
	tp_r := skin_surface_radius(th, 2, TP_R)
	draw_rect(dl, r, tp_rgba(surface_color(th, 2), k), tp_r, tp_rgba(th.border, k), 1)
}

// Pages turned over the finished answer.
turn_pages_draw_leaf :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	if g.leaf_t <= 0 || g.phase != .Done do return
	tp_draw_pile(dl, app, live, x, y + TP_TOP, w, vp, th, mx, my, blocked)
}

// The answer steps aside for a page turned over it.
turn_pages_answer_aside :: proc(dl: ^Draw_List, q0: i32) {
	if g.leaf_t <= 0 do return
	a := 1 - g.leaf_t
	dx := 64 * g.leaf_t
	for &q in dl.quads[q0:dl.count] {
		q.x += dx
		// The clip moves with the quad: left behind, it cut letters off every word while fading out.
		if q.clip_w > 0 do q.clip_x += dx
		q.a *= a
		q.border_a *= a
	}
}

turn_pages_leaf_head :: proc(live: ^Store_Thread, loc: Locale) -> string {
	if !g.leaf || g.phase != .Done || g.front < 0 || g.mi >= len(live.messages) do return ""
	m := &live.messages[g.mi]
	p := &g.pages[g.front]
	if p.start_ms <= 0 || m.started_at <= 0 || m.worked_secs <= 0 do return ""
	at := clamp(int(p.start_ms / 1000 - m.started_at), 1, m.worked_secs)
	return fmt.tprintf(tp_say(loc, "%s of %s", "%s de %s", "%s / %s", "%s / %s", "%s / %s"), tp_dur(at), tp_dur(m.worked_secs))
}

@(private = "file")
tp_draw_pile :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, top, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	W := w + 2 * TP_OUT
	px := x - TP_OUT
	show := g.leaf_t > 0 ? g.leaf_t : 1
	g.pile_r = Rect{px, top, W, g.h + g.tail + 4}
	g.drawn_h = g.h
	g.room = vp.y + vp.h - (top + g.h) - 16
	g.hit_n, g.more_r = 0, {}
	sheet := surface_color(th, 1)
	// Pages that are leaving, then the pile from the back to the front.
	for &s in g.slots {
		if s.seen == g.gen || s.o <= 0 do continue
		at := tp_page_at(s.key)
		if at < 0 do continue
		tp_draw_page(dl, app, live, &g.pages[at], &s, px, top, W, false, sheet, th, show * s.o, vp, mx, my, blocked)
	}
	over := !blocked && rect_contains(vp, mx, my)
	for d := g.order_n - 1; d >= 0; d -= 1 {
		p := &g.pages[g.order[d]]
		s, _ := tp_slot(p.key)
		tp_draw_page(dl, app, live, p, s, px, top, W, d == 0, sheet, th, show * s.o, vp, mx, my, over == false)
	}
	prev := top + g.h
	for d in 0 ..< g.order_n {
		s, _ := tp_slot(g.pages[g.order[d]].key)
		r := Rect{px, top, W, g.h}
		if d > 0 {
			bot := top + g.h + s.y
			r = Rect{px, prev, W, max(0, bot - prev)}
			prev = max(prev, bot)
		}
		g.hits[g.hit_n] = {r = r, key = g.pages[g.order[d]].key}
		g.hit_n += 1
	}
}

@(private = "file")
tp_draw_page :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, p: ^Tp_Page, s: ^Tp_Slot, px, top, W: f32, front: bool, sheet: Color, th: ^Theme, alpha: f32, vp: Rect, mx, my: f32, blocked: bool) {
	a := alpha
	if front do a *= 1 - g.calm
	if a <= 0.01 do return
	if g.fly >= 0 && front && g.fly_back do a *= clamp((g.fly - 0.8) * 5, 0, 1)
	H := g.h
	pw := W * s.k
	// One behind reaches up under the front page's round corners, never out above it.
	ph := front ? H : clamp(TP_PAGE_H * s.k, 1, max(1, H + s.y - 2))
	r := Rect{px + (W - pw) * 0.5 + s.x, top + H + s.y - ph, pw, ph}
	if r.y > vp.y + vp.h || r.y + r.h < vp.y do return
	fill := surface_color(th, 2)
	fill[3] = 1
	if s.done > 0 do fill = mix_rgb(fill, sheet, 0.22 * s.done, 1)
	tp_r := skin_surface_radius(th, 2, TP_R)
	draw_rect(dl, r, tp_rgba(fill, a), tp_r, tp_rgba(th.border, a), 1)
	q0 := dl.count
	strip := front ? tp_strip(p, W, H) : Step_Strip{}
	if front && p.key != TP_TEXT do tp_draw_body(dl, live, p, Rect{r.x, r.y, r.w - strip.used, r.h}, th, s.ft, blocked ? LAYER_AWAY : mx, blocked ? LAYER_AWAY : my, a > 0.9)
	if strip.n > 0 {
		q1 := dl.count
		step_strip_draw(dl, tp_media(p), &strip, rect_inset(r, 1), max(f32(0), tp_r - 1), false, tp_media_key(p), th)
		for &q in dl.quads[q1:dl.count] do q.a *= s.pic
	}
	foot := Rect{r.x + TP_OUT, r.y + r.h - TP_FOOT_H, r.w - 2 * TP_OUT - strip.used, TP_FOOT_H - 1}
	if front && !blocked && !g.leaf && g.phase != .Done && g.phase != .Waiting && rect_contains(r, mx, my) && tp_has_more(live, p, foot.w) {
		lbl := tr(app.locale, tp_is_full() ? .Sbg_Show_Less : .User_Show_More)
		lw := measure_text(lbl, 13)
		if s.ft < 1 && (len(g.body) > 0 || len(g.body_prose) > 0) do if h := tp_audio_h(p, foot.w, tp_is_full(), true); h > 0 do foot.y -= (h + 4) * (1 - s.ft) // on the last line of words, not over the players
		g.more_r = Rect{foot.x + foot.w - lw - 6, foot.y, lw + 12, foot.h}
		if s.ft < 1 do draw_rect(dl, Rect{g.more_r.x - 4, foot.y + 4, lw + 10, foot.h - 8}, tp_rgba(fill, 1 - s.ft)) // over the last line's end
		draw_text_centered_y(dl, lbl, foot.x + foot.w - lw, foot, 13, rect_contains(g.more_r, mx, my) ? th.text : th.text_secondary)
		foot.w -= lw + 16
	}
	if s.ft > 0.01 && p.key != TP_TEXT || s.ft > 0.01 && !front {
		hov := !front && !blocked && rect_contains(Rect{r.x, r.y + r.h - TP_FOOT_H, r.w, TP_FOOT_H}, mx, my)
		q1 := dl.count
		tp_draw_words(dl, app, p, foot, hov, th)
		for &q in dl.quads[q1:dl.count] do q.a *= s.ft
	}
	if a < 1 do for &q in dl.quads[q0:dl.count] do q.a *= a
}

// What a step has come to, after its name: how long it runs, lines added and taken out, "42 passed".
@(private = "file")
Tp_Result :: struct {
	add, del, res: string,
	w:             f32, // with the gap before it
}

@(private = "file")
tp_result :: proc(p: ^Tp_Page, loc: Locale, pt: f32) -> (r: Tp_Result) {
	r.res = p.res
	if p.run && (p.kind == .Command || p.kind == .Other || p.kind == .Web || p.kind == .Thinking) && p.start_ms > 0 && g.phase != .Stopped {
		if secs := int((live_now_ms() - p.start_ms) / 1000); secs >= 2 {
			r.res = tp_dur(secs)
			if p.last_ms >= 1000 do r.res = fmt.tprintf(tp_say(loc, "%s, last time %s", "%s, la última vez %s", "%s，上次 %s", "%s（前回 %s）", "%s (이전 %s)"), r.res, tp_dur(int(p.last_ms / 1000)))
		}
	}
	if p.kind == .Edit {
		if p.add > 0 do r.add = fmt.tprintf("+%d", p.add)
		if p.del > 0 do r.del = fmt.tprintf("−%d", p.del)
	}
	if len(r.add) > 0 do r.w += measure_text(r.add, pt) + 5
	if len(r.del) > 0 do r.w += measure_text(r.del, pt) + 5
	if len(r.res) > 0 do r.w += measure_text(r.res, pt)
	if r.w > 0 do r.w += 9
	return
}

@(private = "file")
tp_draw_result :: proc(dl: ^Draw_List, res: Tp_Result, x: f32, r: Rect, pt: f32, bad: bool, col: Color, th: ^Theme) {
	green, red := wl_counts_colors(th)
	x := x + 9
	if len(res.add) > 0 do x += draw_text_centered_y(dl, res.add, x, r, pt, green) + 5
	if len(res.del) > 0 do x += draw_text_centered_y(dl, res.del, x, r, pt, red) + 5
	if len(res.res) > 0 do draw_text_centered_y(dl, res.res, x, r, pt, bad ? red : col)
}

@(private = "file")
tp_draw_words :: proc(dl: ^Draw_List, app: ^App_State, p: ^Tp_Page, r: Rect, hov: bool, th: ^Theme) {
	pt := f32(13)
	lit := p.run || hov
	vc := lit ? th.text_secondary : th.text_muted
	wc := lit ? th.text : th.text_secondary
	// The result keeps its room; the name gives way.
	res := tp_result(p, app.locale, pt)
	x, right := r.x, r.x + r.w - res.w
	if len(p.verb) > 0 do x += draw_text_centered_y(dl, p.verb, x, r, pt, vc) + 4
	if avail := right - x; avail > 8 && len(p.what) > 0 {
		ww := min(avail, measure_text(p.what, pt) + 1)
		draw_text_ellipsized(dl, p.what, x, r, ww, pt, wc)
		x += ww
	}
	tp_draw_result(dl, res, x, r, pt, p.bad, vc, th)
}

// `foot`: how much of its words are under it, 0..1.
// Its audio lies under what it says. `plays`: it takes presses there.
@(private = "file")
tp_draw_body :: proc(dl: ^Draw_List, live: ^Store_Thread, p: ^Tp_Page, r: Rect, th: ^Theme, foot: f32 = 1, mx: f32 = LAYER_AWAY, my: f32 = LAYER_AWAY, plays := false) {
	full := tp_is_full()
	tp_body(live, p, full)
	r := r
	if h := tp_audio_h(p, r.w - 2 * TP_OUT, full, false); h > 0 {
		list, named := tp_audio(p)
		at := Rect{r.x + TP_OUT, r.y + r.h - (TP_BARE_Y * 0.5 + (TP_BODY_Y - TP_BARE_Y) * foot) - h, r.w - 2 * TP_OUT, h}
		was := clip_push(dl, rect_inset(r, 1))
		audio_rows_draw(dl, list, at, named, full, th, mx, my, plays) // audio_player.odin
		dl.clip = was
		r.h -= h + AUD_GAP
	}
	win := Rect{r.x + TP_OUT, r.y + 10, r.w - 2 * TP_OUT, max(1, r.h - (tp_is_said(p) ? 20 : TP_BARE_Y + (TP_BODY_Y - TP_BARE_Y) * foot))}
	old := clip_push(dl, win)
	defer dl.clip = old
	old_fade := dl.fade
	defer dl.fade = old_fade
	if p.ask {
		tp_draw_asked(dl, win, full, th)
		return
	}
	if len(g.body_prose) > 0 {
		buf: [256]Wrapped_Line
		n := wrap_text_lines(g.body_prose, win.w, 13.5, .Regular, buf[:])
		ch := f32(n) * 21
		over := max(0, ch - win.h)
		off := full ? clamp(g.full_y, 0, over) : over
		if full {
			g.full_max = over
		} else if front := g.front >= 0 && p == &g.pages[g.front]; front { // a new line comes up from under the last one
			if g.roll_at == g_frame_now || g.roll_y > over do g.roll_y = over
			tp_ease(&g.roll_y, over, 0.06)
			off = g.roll_y
		}
		dl.fade = scroll_fade_make(win, off, ch)
		q0 := dl.count
		for ln, i in buf[:n] {
			ly := win.y + f32(i) * 21 - off
			if ly + 21 < win.y || ly > win.y + win.h do continue
			draw_text(dl, g.body_prose[ln.start:ln.end], win.x, ly + 15.5, 13.5, tp_is_said(p) ? th.text : th.text_muted)
		}
		if !full && p.kind == .Thinking && tp_speaks() {
			// It comes as the answer does (stream_soft_mask.odin).
			_ = stream_mask_apply(dl, q0, live.id, -1 - g.mi * 4096 - p.key, g.prose_len, p.run, text_bottom = win.y + ch - off, rtl = words_text_is_rtl(g.body_prose), fresh = theme_fresh(th))
		}
		return
	}
	n := len(g.body)
	ch := f32(n) * TP_LINE_H
	over := max(0, ch - win.h)
	off: f32 = 0
	switch {
	case full:
		g.full_max = over
		off = clamp(g.full_y, 0, over)
	case p.kind == .Read:
		// The file passes by, once, at reading pace.
		far := min(over, 420)
		if !tp_still() && g.phase == .Live && far > 0 {
			t := clamp(f32(g_frame_now - g.roll_at) / max(0.6, far / 170), 0, 1)
			g.roll_y = far * t * t * (3 - 2 * t)
			if t < 1 do g.moving = true
		}
		off = min(g.roll_y, over)
	case p.kind == .Edit:
		if g.roll_y == 0 || g.roll_y > over do g.roll_y = over
		tp_ease(&g.roll_y, over, 0.045)
		off = g.roll_y
	}
	dl.fade = scroll_fade_make(win, off, ch)
	green, red := wl_counts_colors(th)
	fresh := theme_fresh(th)
	state := Syn_State.None
	for ln, i in g.body {
		ly := win.y + f32(i) * TP_LINE_H - off
		if ly > win.y + win.h do break
		bl := ly + 13
		vis := ly + TP_LINE_H >= win.y
		lx := win.x
		hit := g.proof_on && g.proof_word_n > 0 && tp_has_word(ln.text, string(g.proof_word[:g.proof_word_n]))
		col := hit ? th.text : th.text_secondary
		switch ln.mark {
		case '#':
			if vis do draw_text(dl, ln.text, lx, bl, 13, th.text, .Medium)
			state = .None
			continue
		case '$':
			if vis do draw_text(dl, "$", lx, bl, TP_PT, th.text_muted, .Mono)
			lx += 14
			col = th.text
		case '.':
			lx += 14
			col = th.text
		case 'g':
			if vis do draw_text(dl, ln.text, lx, bl, 13, th.text_muted)
			continue
		case '>':
			col = th.text
		case '+', '-', ' ':
			if vis && ln.mark != ' ' do draw_text(dl, ln.mark == '+' ? "+" : "−", lx, bl, TP_PT, ln.mark == '+' ? green : red, .Mono)
			lx += 12
		}
		if !vis && g.body_lang == .None do continue
		q0 := dl.count
		state = td_draw_syn_line(dl, ln.text, ln.mark == 0 || ln.mark == '+' || ln.mark == '-' || ln.mark == ' ' ? g.body_lang : .None, state, lx, bl, TP_PT, win.x + win.w - lx, col, th)
		asks := ln.mark == '$' || ln.mark == '>' || ln.mark == '.'
		if vis do tp_tint(dl, q0, fresh, asks && p.run && g.phase == .Live ? 1 : tp_wet(ln.at)) // what runs stays fresh until it has ended
	}
	if tp_ticks_on(p) do tp_draw_ticks(dl, p, Rect{win.x, win.y + f32(n) * TP_LINE_H, win.w, win.h - f32(n) * TP_LINE_H}, th)
}

@(private = "file")
tp_asked_h :: proc(w: f32) -> (ch: f32) {
	buf: [32]Wrapped_Line
	for ln in g.body do ch += f32(wrap_text_lines(ln.text, w, 13.5, .Regular, buf[:])) * 21 + (ln.mark == 'a' ? 10 : 2)
	return max(0, ch - 10)
}

// The question, quiet, and the person's answer under it.
@(private = "file")
tp_draw_asked :: proc(dl: ^Draw_List, win: Rect, full: bool, th: ^Theme) {
	buf: [32]Wrapped_Line
	ch := tp_asked_h(win.w)
	over := max(0, ch - win.h)
	off := full ? clamp(g.full_y, 0, over) : over
	if full do g.full_max = over
	dl.fade = scroll_fade_make(win, off, ch)
	y := win.y - off
	for ln in g.body {
		n := wrap_text_lines(ln.text, win.w, 13.5, .Regular, buf[:])
		for w in buf[:n] {
			draw_text(dl, ln.text[w.start:w.end], win.x, y + 15.5, 13.5, ln.mark == 'a' ? th.text : th.text_muted)
			y += 21
		}
		y += ln.mark == 'a' ? 10 : 2
	}
}

// A step that runs and has shown nothing yet.
@(private = "file")
tp_ticks_on :: proc(p: ^Tp_Page) -> bool {
	return p.run && p.kind != .Read && p.kind != .Edit && p.kind != .Thinking && len(g.body) <= 1 && p.start_ms > 0
}

// The card holds more than it shows, and a click opens it. Its body is the one read last.
@(private = "file")
tp_has_more :: proc(live: ^Store_Thread, p: ^Tp_Page, w: f32) -> bool {
	if p.run || p.key >= TP_TEXT || tp_is_said(p) do return false
	if p.kind == .Read && p.n > 1 || tp_body_h(p, w) > TP_PAGE_H - TP_BODY_Y do return true
	if list, _ := tp_audio(p); len(list) > audio_per_row(len(list), w) do return true
	if p.ask || p.kind == .Read || p.kind == .Edit || p.kind == .Thinking do return false
	d, _ := tool_detail_get(live.id, g.mi, p.last)
	if strings.count(strings.trim_right_space(d.output), "\n") >= 3 do return true
	if strings.index_byte(strings.trim_space(activity_unwrap_shell(d.command)), '\n') > 0 do return true
	if len(g.body) > 1 && g.body[1].mark == '.' do return true // open, the command takes several lines
	return len(g.body) > 0 && measure_text(g.body[0].text, TP_PT, .Mono) > w - 14
}

// How many marks fit a row, the first row shown and how many are.
@(private = "file")
tp_tick_rows :: proc(p: ^Tp_Page, w: f32) -> (per, first, rows: int) {
	secs := int(max(0, live_now_ms() - p.start_ms) / 1000)
	top := max(secs, int(p.last_ms / 1000))
	per = clamp(int((w - 2) / 80) * 10, 20, 60)
	first = max(0, max(0, secs - 1) / per - 2)
	rows = clamp((top + per - 1) / per - first, 0, 3)
	return
}

// Nothing comes out: a mark a second, over the marks of how long it took last time.
@(private = "file")
tp_draw_ticks :: proc(dl: ^Draw_List, p: ^Tp_Page, r: Rect, th: ^Theme) {
	end := live_now_ms()
	if g.phase == .Stopped do return
	secs := int(max(0, end - p.start_ms) / 1000)
	top := max(secs, int(p.last_ms / 1000))
	if top <= 0 do return
	per, first, rows := tp_tick_rows(p, r.w)
	for k in first ..< first + rows {
		for i in 0 ..< min(per, top - k * per) {
			at := k * per + i
			h: f32 = (i + 1) % 10 == 0 ? 12 : 8
			c := at == secs - 1 ? th.text : at < secs ? th.text_secondary : th.text_muted
			c[3] *= at < secs ? 0.85 : 0.35
			draw_rect(dl, Rect{r.x + f32(i) * 8, r.y + f32(k - first) * TP_LINE_H + 9 - h * 0.5, 2, h}, c, 1)
		}
	}
}

// ── The command goes to the card that asks about it ──────────────────────────

@(private = "file")
tp_fly_step :: proc(app: ^App_State, live: ^Store_Thread, was: Tp_Phase, fresh: bool) {
	if g.phase == .Waiting {
		if was != .Waiting && !fresh && !tp_still() {
			if _, ap := approval_ui_pending(app); ap != nil && tp_focused(app, live.id) && ap.tool == "Bash" && g.pile_r.w > 0 {
				cmd := strings.trim_space(len(ap.preview) > 0 ? ap.preview : ap.detail)
				if nl := strings.index_byte(cmd, '\n'); nl > 0 do cmd = cmd[:nl]
				g.fly_cmd_n = copy(g.fly_cmd[:], cmd)
				g.fly, g.fly_back, g.fly_from = 0, false, Rect{g.pile_r.x, g.pile_r.y, g.pile_r.w, g.drawn_h}
			} else {
				g.fly_cmd_n = 0
			}
		}
	} else if was == .Waiting && g.phase == .Live && g.fly_cmd_n > 0 && g.card_r.w > 0 && !tp_still() {
		g.fly, g.fly_back, g.fly_from = 0, true, g.card_r
	}
	if g.fly >= 0 {
		g.fly += g.dt / TP_FLY_S
		g.moving = true
		if g.fly >= 1 {
			g.fly = -1
			if g.fly_back do g.fly_cmd_n = 0
		}
	}
}

@(private = "file")
tp_bezier :: proc(t: f32) -> f32 { // cubic-bezier(.32,.72,0,1)
	lo, hi: f32 = 0, 1
	u := t
	for _ in 0 ..< 18 {
		u = (lo + hi) * 0.5
		v := 1 - u
		if 3 * v * v * u * 0.32 + u * u * u < t do lo = u
		else do hi = u
	}
	v := 1 - u
	return 3 * v * v * u * 0.72 + 3 * v * u * u + u * u * u
}

// After the card is drawn: its quads start at `q0`.
turn_pages_draw_flight :: proc(dl: ^Draw_List, q0: i32, th: ^Theme) {
	card := g_perm_ui.card_hit.card_r
	if card.w > 0 do g.card_r = card
	if !g.bound || g.fly < 0 do return
	to := g.fly_back ? Rect{g.pile_r.x, g.pile_r.y, g.pile_r.w, g.fit_h} : card
	if to.w <= 0 do return
	e := tp_bezier(clamp(g.fly, 0, 1))
	mix :: proc(a, b, t: f32) -> f32 {return a + (b - a) * t}
	f := g.fly_from
	r := Rect{mix(f.x, to.x, e), mix(f.y, to.y, e), mix(f.w, to.w, e), mix(f.h, to.h, e)}
	page := Rect{f.x + TP_OUT, f.y + 23, 0, 0}
	code := Rect{card.x, card.y, 0, 0}
	if g_ff_ask_code_at != {} do code.x, code.y = g_ff_ask_code_at[0], g_ff_ask_code_at[1]
	else do code.x, code.y = to.x + 30, to.y + 70
	a, b := page, code
	if g.fly_back do a, b = Rect{f.x + 30, f.y + 76, 0, 0}, Rect{to.x + TP_OUT, to.y + 23, 0, 0}
	shown := g.fly_back ? f32(0) : clamp((g.fly - 0.55) / 0.45, 0, 1)
	if !g.fly_back do for &q in dl.quads[q0:dl.count] {
		q.a *= shown
		q.border_a *= shown
	}
	k := 1 - shown
	fill := surface_color(th, 2)
	draw_rect(dl, r, {fill[0], fill[1], fill[2], k}, mix(g.fly_back ? FF_ASK_CARD_RADIUS : TP_R, g.fly_back ? TP_R : FF_ASK_CARD_RADIUS, e), tp_rgba(th.border, k), 1)
	tx, ty := mix(a.x, b.x, e), mix(a.y, b.y, e)
	old := clip_push(dl, Rect{r.x, r.y, max(1, r.w - 12), r.h})
	draw_text(dl, "$", tx, ty, TP_PT, tp_rgba(th.text_muted, k), .Mono)
	draw_text(dl, string(g.fly_cmd[:g.fly_cmd_n]), tx + 14, ty, TP_PT, tp_rgba(th.text, k), .Mono)
	dl.clip = old
}

// ── Proof ────────────────────────────────────────────────────────────────────
// A number or a file in the answer, and the page it came from. Nothing is guessed: the number must be a
// result some command showed, the file one that was edited.

@(private = "file")
tp_num :: proc(w: string) -> (n, unit: string, ok: bool) {
	i := 0
	for i < len(w) && (w[i] >= '0' && w[i] <= '9' || i > 0 && (w[i] == '.' || w[i] == ',')) do i += 1
	if i == 0 do return
	for c in transmute([]u8)w[i:] do if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '%') do return
	d, _ := strings.remove_all(w[:i], ",", context.temp_allocator)
	return d, w[i:], true
}

@(private = "file")
tp_has_word :: proc(text, word: string) -> bool {
	wn, wu, num := tp_num(word)
	for raw in strings.fields(text, context.temp_allocator) {
		f := strings.trim(raw, ".,:;()[]|`'\"")
		if f == word do return true
		if n, u, ok := tp_num(f); num && ok && n == wn && u == wu do return true
	}
	return false
}

@(private = "file")
tp_source :: proc(word: string) -> int {
	_, _, num := tp_num(word)
	if !num {
		dot := strings.last_index_byte(word, '.')
		if dot <= 0 || len(word) - dot > 6 || dot == len(word) - 1 do return -1
		base := att_base_name(word)
		#reverse for &p, i in g.pages do if p.kind == .Edit && p.status != .Failed && p.status != .Denied && att_base_name(p.path) == base do return i
		return -1
	}
	#reverse for &p, i in g.pages {
		if p.kind != .Command || p.status == .Failed || p.status == .Denied || p.run do continue
		if tp_has_word(p.res, word) do return i
		if len(word) < 2 do continue // a lone digit in the output proves nothing
		t := p.tail
		for _ in 0 ..< 3 {
			nl := strings.last_index_byte(t, '\n')
			if tp_has_word(t[nl + 1:], word) do return i
			if nl < 0 do break
			t = t[:nl]
		}
	}
	return -1
}

// After the answer's words were drawn: underlines what can be shown, and notes what the pointer is on.
turn_pages_proofs :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, r: Rect, run0: int, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) {
	g.answer_r = r
	want := -1
	over := !blocked && rect_contains(vp, mx, my) && rect_contains(r, mx, my) && !g.leaf && !app.words_sel.active
	if over || g.proof_on {
		if len(g.pages) == 0 && g.mi < len(live.messages) {
			m := &live.messages[g.mi]
			tp_build(live, m, m.text, app)
		}
		for &run in app.words_wi.runs[run0:app.words_wi.run_count] {
			if run.rtl || run.line_rtl || run.code_line > 0 do continue
			t := run.text
			for i := 0; i < len(t); {
				for i < len(t) && t[i] == ' ' do i += 1
				j := i
				for j < len(t) && t[j] != ' ' do j += 1
				if i == j do break
				w0 := strings.trim_left(t[i:j], "(`\"'")
				word := strings.trim_right(w0, ".,:;)!?`\"'")
				at := i + (j - i - len(w0))
				i = j
				if len(word) == 0 || len(word) > 40 || !(word[0] >= '0' && word[0] <= '9' || strings.index_byte(word, '.') > 0) do continue
				src := tp_source(word)
				if src < 0 do continue
				wx := run.r.x + measure_text(t[:at], run.size_pt, run.style)
				ww := measure_text(word, run.size_pt, run.style)
				wr := Rect{wx - 2, run.r.y - 1, ww + 4, run.r.h + 2}
				on := over && rect_contains(wr, mx, my)
				if on {
					want = src
					if g.proof_key != src || string(g.proof_word[:g.proof_word_n]) != word || !g.proof_on {
						if g.proof_key != src || string(g.proof_word[:g.proof_word_n]) != word do g.proof_at = g_frame_now
						if !g.proof_on || g.proof_t == 1 {
							g.proof_key, g.proof_r = src, wr
							g.proof_word_n = copy(g.proof_word[:], word)
						}
					}
				}
				if over || g.proof_on && g.proof_key == src && g.proof_r == wr {
					c := on ? th.text : th.text_muted
					draw_rect(dl, Rect{wx, math.round(run.r.y + run.r.h * 0.5 + run.size_pt * 0.5), ww, 1}, c)
				}
			}
		}
	}
	stay := want >= 0 || g.proof_on && rect_contains(g.proof_page, mx, my)
	if stay {
		if !g.proof_on {
			if g_frame_now - g.proof_at >= 0.09 do g.proof_on = true
			g.moving = true
		} else {
			g.proof_at = g_frame_now
		}
	} else if g.proof_on {
		if g_frame_now - g.proof_at >= 0.12 do g.proof_on = false
		g.moving = true
	}
	tp_ease(&g.proof_t, g.proof_on ? 1 : 0, 0.05, 0.01)
}

// Over everything in the chat: the page a number came from.
turn_pages_draw_proof :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, w: f32, vp: Rect, th: ^Theme) {
	g.proof_page, g.proof_card = {}, {}
	if !g.bound || g.proof_t <= 0 || g.phase != .Done || g.proof_key < 0 || g.proof_key >= len(g.pages) do return
	p := &g.pages[g.proof_key]
	top := g.answer_r.y + g.answer_r.h + 4
	ph := tp_fit_h(live, p, w)
	if top + ph + 8 > vp.y + vp.h do top = g.proof_r.y - ph - 6
	t := g.proof_t
	r := Rect{x - TP_OUT, top - 7 * (1 - t), w + 2 * TP_OUT, ph}
	g.proof_card = r
	g.proof_page = Rect{r.x, min(r.y, g.proof_r.y), r.w, max(r.y + r.h, g.proof_r.y + g.proof_r.h) - min(r.y, g.proof_r.y)}
	q0 := dl.count
	tp_r := skin_surface_radius(th, 2, TP_R)
	draw_shadow(dl, r, tp_r, 24, 8, Color{0, 0, 0, th.dark ? 0.4 : 0.1})
	fill := surface_color(th, 2)
	draw_rect(dl, r, {fill[0], fill[1], fill[2], 1}, tp_r, th.border, 1)
	h := g.h
	tp_draw_body(dl, live, p, r, th)
	g.h = h
	tp_draw_words(dl, app, p, Rect{r.x + TP_OUT, r.y + r.h - TP_FOOT_H, r.w - 2 * TP_OUT, TP_FOOT_H - 1}, false, th)
	if t < 1 do for &q in dl.quads[q0:dl.count] {
		q.a *= t
		q.border_a *= t
	}
}

// ── Pointer and keys ─────────────────────────────────────────────────────────

@(private = "file")
tp_look :: proc(key: int, by_key := false) {
	g.pin, g.leaf, g.leaf_key = key, key >= 0, by_key && key >= 0
	g.full_y, g.body_key = 0, 0
	g.wide, g.wide_want = false, false
	g.proof_on, g.proof_t = false, 0
	chat_height_ui_rev_bump()
}

// While the agent works: this page in front, all of it, with the others under it. -1: the newest again.
@(private = "file")
tp_pick :: proc(key: int, by_key := false) {
	g.pin, g.leaf, g.leaf_key = key, false, by_key && key >= 0
	g.full_y, g.body_key = 0, 0
	chat_height_ui_rev_bump()
}

// On the open rows, under the page in front.
@(private = "file")
tp_on_rows :: proc(y: f32) -> bool {return g.wide && y > g.pile_r.y + g.h - 6}

// One page back (-1) or on (+1). False: there is none.
turn_pages_leaf :: proc(app: ^App_State, live: ^Store_Thread, n: int) -> bool {
	if !g.bound || g.phase == .Off || g.phase == .Waiting do return false
	if g.phase == .Done && g.mi < len(live.messages) {
		m := &live.messages[g.mi]
		if msg_steps_is_open(m, false) do return false // they are all there already
		g.pages_key = 0
		tp_build(live, m, m.text == TURN_STOPPED_TEXT ? "" : m.text, app)
	}
	np := len(g.pages)
	if g.phase == .Done {
		to := (g.pin >= 0 ? tp_page_at(g.pin) : np - 1) + n
		if to < 0 || to >= np do return false
		tp_look(to == np - 1 ? -1 : g.pages[to].key, true)
		return true
	}
	at := g.pin >= 0 ? tp_page_at(g.pin) : (g.newest >= 0 ? tp_page_at(g.newest) : g.front)
	to := at + n
	if at < 0 || to < 0 || to >= min(np, g.shown) do return false
	tp_pick(g.pages[to].key == g.newest ? -1 : g.pages[to].key, true)
	return true
}

// Events over the pages, after everything that floats. True: used up.
turn_pages_event :: proc(app: ^App_State, live: ^Store_Thread, ev, cev: Event, vp: Rect) -> bool {
	if live != nil do turn_pages_pick(live.id)
	if !g.bound || live == nil || live.id != string(g.tid[:g.tid_len]) || app.beh.overlay_count > 0 do return false
	in_vp := rect_contains(vp, ev.x, ev.y)
	pile := g.pile_r
	on := in_vp && pile.w > 0 && rect_contains(pile, cev.x, cev.y)
	#partial switch ev.kind {
	case .Mouse_Move:
		was := g.inside
		g.inside = on
		if g.phase != .Done && !g.leaf {
			// Over the edges the pages slide apart.
			edge := g.pile_r.y + g.h - (g.wide ? 6 : 1)
			below := g.wide && in_vp && cev.x >= g.pile_r.x && cev.x <= g.pile_r.x + g.pile_r.w // open, they may have moved up from under the pointer
			reads := g.wide && g.pin >= 0 && on // a picked page: up on it to read, the rows wait for the next one
			wide := (on || below) && (cev.y > edge || reads) && g.order_n > 1 && !app.words_sel.dragging // a click leaves an empty selection behind: only a drag counts
			if wide != g.wide_want do g.wide_want, g.wide_at = wide, g_frame_now // tp_wide_step opens or closes them
		}
		if was && !on && g.leaf && !g.leaf_key do tp_look(-1)
		return false
	case .Mouse_Down:
		if !in_vp do return false
		if g.act != .None && rect_contains(g.act_r, cev.x, cev.y) {
			if g.act == .Resume {
				g.stop_n = 0
				_ = daemon_client_turn_resume_now(&app.client, live.id)
			} else {
				g.retry = true // the agent can't be told to hurry: stop it and go on from there
				daemon_client_stop_thread(&app.client, live.id)
			}
			return true
		}
		if g.phase == .Done && g.leaf {
			tp_look(-1)
			return true
		}
		if !on do return false
		if g.leaf {
			tp_look(-1)
			return true
		}
		if g.phase == .Done || g.phase == .Waiting do return false
		for h, d in g.hits[:g.hit_n] {
			if !rect_contains(h.r, cev.x, cev.y) do continue
			if d == 0 {
				if h.key == g.pin && cev.y > h.r.y + h.r.h - TP_FOOT_H do tp_pick(-1)
				else if h.key == TP_TEXT do return false // selecting the words
				else if tp_is_said(&g.pages[g.front]) { // all of it is there: a click only puts it back
					if g.pin < 0 do return true
					tp_pick(-1)
				}
				else if g.pin < 0 do tp_pick(h.key)
				else do return true
			} else {
				g.held_at = g_frame_now
				tp_pick(h.key == g.newest ? -1 : h.key)
			}
			return true
		}
	case .Scroll:
		if !on || abs(ev.dx) > abs(ev.dy) do return false
		if tp_on_rows(cev.y) {
			to := clamp(g.rows_y - ev.dy, 0, f32(max(0, g.shown - 1 - g.rows)) * TP_FOOT_H)
			if to == g.rows_y do return false
			g.rows_y = to
			g.held_at = g_frame_now
			return true
		}
		if tp_is_full() && g.full_max > 0 {
			to := clamp(g.full_y - ev.dy, 0, g.full_max)
			if to == g.full_y do return false
			g.full_y = to
			return true
		}
	case .Key_Down:
		if ev.mods != 0 || g.phase == .Waiting do return false
		#partial switch ev.key {
		case .Escape:
			if g.pin < 0 do return false
			tp_look(-1)
			return true
		case .Left, .Right:
			if app.composer_field.len > 0 || app.beh.focused_id != ID_COMPOSER_INPUT && app.beh.focused_id != Widget_Id(0) do return false
			return turn_pages_leaf(app, live, ev.key == .Left ? -1 : 1)
		}
	}
	return false
}

turn_pages_done_bound :: proc(live: ^Store_Thread, mi: int) -> bool {return tp_is_bound(live, mi) && g.phase == .Done}

// The reply's height changes with its pages.
turn_pages_height_key :: proc(key: u64, live: ^Store_Thread, mi: int) -> u64 {
	if !tp_is_bound(live, mi) || g.phase == .Off do return key
	h := u64(transmute(u32)(g.phase == .Done && g.leaf_t == 0 ? 0 : g.h + g.tail)) << 32 | u64(transmute(u32)(g.floor_h + (g.leaf_t > 0 ? 0.5 : 0)))
	return (key ~ h ~ u64(g.phase)) * 0x100000001b3 | 1
}

// ── Behind "Worked for" ──────────────────────────────────────────────────────
//
// Opened, a finished reply shows the same pages, slid apart in the order they happened, each by its
// words. A click opens one in place, under its words; nothing above it moves. Any reply can be open, also
// while a later turn works, so each has a view of its own.

@(private = "file")
TO_ROWS :: 12 // the latest ones; a line above them brings the rest
@(private = "file")
TO_MEDIA_H :: f32(148) // an opened step with a picture is at least this high

@(private = "file")
To_Page :: struct { // one opened, or on its way shut
	key:      int,
	open:     bool,
	h:        f32,
	full_y:   f32,
	full_max: f32,
	arena:    virtual.Arena,
	has:      bool, // the arena exists
	body:     []Tp_Line,
	prose:    string,
	lang:     Syn_Lang,
	body_key: u64,
	body_id:  int,
}

@(private = "file")
To_Hit :: struct {
	r, body: Rect,
	key:     int, // -1: the earlier steps
}

@(private = "file")
To_View :: struct {
	tp:       Tp, // its pages; in `g`'s place while they are read or drawn
	t:        f32, // 0 folded, 1 apart
	all:      bool,
	total:    f32,
	open:     [4]To_Page,
	moving:   bool,
	hold:     bool, // keep the place that was clicked while it moves
	hold_y:   f32,
	hits:     [64]To_Hit,
	hit_n:    int,
}

@(private = "file")
views: [dynamic]^To_View
@(private = "file")
views_moving: bool

@(private = "file")
to_is :: proc(v: ^To_View, live: ^Store_Thread, mi: int) -> bool {
	return v.tp.bound && v.tp.mi == mi && string(v.tp.tid[:v.tp.tid_len]) == live.id
}

@(private = "file")
to_view :: proc(live: ^Store_Thread, mi: int, make_one: bool) -> ^To_View {
	for v in views do if to_is(v, live, mi) do return v
	if !make_one do return nil
	v: ^To_View
	for o in views do if !o.tp.bound || len(views) >= 8 && string(o.tp.tid[:o.tp.tid_len]) != live.id {
		v = o
		break
	}
	if v == nil {
		if cap(views) == 0 do views = make([dynamic]^To_View, 0, 8, runtime.heap_allocator())
		v = new(To_View, runtime.heap_allocator())
		append(&views, v)
	}
	swap_big(&g, &v.tp)
	tp_bind(live, mi)
	g.phase = .Done
	swap_big(&g, &v.tp)
	v.t, v.all, v.total, v.moving, v.hold, v.hit_n = 0, false, 0, false, false, 0
	for &o in v.open do o.key, o.open, o.h, o.body_key = -1, false, 0, 0
	return v
}

// The page's inside takes `g`'s place, or gives it back.
@(private = "file")
to_swap_body :: proc(o: ^To_Page) {
	if !o.has {
		_ = virtual.arena_init_growing(&o.arena, 64 * 1024)
		o.has = true
	}
	g.body_arena, o.arena = o.arena, g.body_arena
	g.body, o.body = o.body, g.body
	g.body_prose, o.prose = o.prose, g.body_prose
	g.body_lang, o.lang = o.lang, g.body_lang
	g.body_key, o.body_key = o.body_key, g.body_key
	g.body_id, o.body_id = o.body_id, g.body_id
	g.full_y, o.full_y = o.full_y, g.full_y
	g.full_max, o.full_max = o.full_max, g.full_max
}

@(private = "file")
to_inside_h :: proc(app: ^App_State, live: ^Store_Thread, p: ^Tp_Page, w: f32) -> f32 {
	tp_body(live, p, true)
	shows := tp_shows_media(p)
	h := shows ? TO_MEDIA_H : 0
	// Its pictures take some of the width, more of it the higher it is, and narrower words and players make
	// it higher again. Their share has a limit, so this settles.
	for _ in 0 ..< 6 {
		room := shows ? max(1, w - tp_strip(p, w + 2 * TP_OUT, h, TO_MEDIA_H).used) : w
		ch := tp_body_h(p, room)
		audio := tp_audio_h(p, room, true, ch > 0)
		if ch <= 0 && audio <= 0 && !shows do return 0
		was := h
		h = max(h, min(ch, max(90, min(360, app.last_chat_vp_h - 160))) + audio + 14)
		if h <= was || !shows do break
	}
	return h
}

@(private = "file")
to_can_open :: proc(live: ^Store_Thread, p: ^Tp_Page, w: f32) -> bool {
	if p.ask do return len(p.verb) > 0
	if d, ok := tool_detail_get(live.id, g.mi, p.last); ok && tool_detail_has_body(d) do return true
	return p.kind == .Narration && measure_text(p.what, 13) > w
}

@(private = "file")
to_opened :: proc(v: ^To_View, key: int) -> ^To_Page {
	for &o in v.open do if o.key == key do return &o
	return nil
}

@(private = "file")
to_from :: proc(v: ^To_View) -> int {
	n := len(g.pages)
	return v.all || n <= TO_ROWS + 1 ? 0 : n - TO_ROWS
}

@(private = "file")
to_step :: proc(app: ^App_State, live: ^Store_Thread, v: ^To_View, w, dt: f32) {
	m := &live.messages[v.tp.mi]
	open := msg_steps_is_open(m, false)
	swap_big(&g, &v.tp)
	defer swap_big(&g, &v.tp)
	g.dt, g.moving = dt, false
	tp_build(live, m, "", app, true)
	g.pile_r.w = w + 2 * TP_OUT
	tp_ease(&v.t, open ? 1 : 0, 0.045, 0.005)
	from := to_from(v)
	rows := f32(len(g.pages) - from + (from > 0 ? 1 : 0)) * TP_FOOT_H
	for &o in v.open do if o.key >= 0 {
		at := tp_page_at(o.key)
		want: f32 = 0
		if at >= 0 && o.open {
			to_swap_body(&o)
			want = to_inside_h(app, live, &g.pages[at], w)
			to_swap_body(&o)
		}
		tp_ease(&o.h, want, 0.045)
		if at < 0 || !o.open && o.h == 0 do o.key = -1
		else if at >= from do rows += o.h
	}
	v.total = rows > 0 ? v.t * (WL_HEAD_GAP + rows) : 0
	v.moving = g.moving
	if !open && v.t == 0 do g.bound = false
}

// Before the chat is laid out: once a frame for each chat on screen.
turn_open_sync :: proc(app: ^App_State, live: ^Store_Thread, w: f32) {
	dt := g.dt
	for v in views {
		if !v.tp.bound || live == nil || string(v.tp.tid[:v.tp.tid_len]) != live.id do continue
		if v.tp.mi >= len(live.messages) || live.messages[v.tp.mi].from_user {
			v.tp.bound = false
			continue
		}
		was := v.total
		to_step(app, live, v, w, dt)
		if v.moving do views_moving = true
		// The chat reads until it has stopped, and then sees whether its end is still in view.
		if _, sent := app.chat_follow.mode.(Chat_Sent); v.hold && !sent do app.chat_follow.mode = v.moving ? Chat_Mode(Chat_Read{}) : Chat_Mode(Chat_Settle{})
		if !v.moving do v.hold = false
		if v.moving || v.total != was do chat_height_ui_rev_bump()
	}
}

// At the start of a frame: what was clicked stays under the pointer while the chat grows below it.
turn_open_tick :: proc(app: ^App_State) {
	for v in views do if v.hold && v.moving && v.tp.bound do chat_follow_hold(app, v.hold_y)
}

// The person is about to open or close this reply.
turn_open_note :: proc(live: ^Store_Thread, mi: int, y: f32) {
	v := to_view(live, mi, true)
	v.hold, v.hold_y, v.moving = true, y, true
}

// What it takes under the reply's line.
turn_open_h :: proc(app: ^App_State, live: ^Store_Thread, mi: int, w: f32) -> f32 {
	v := to_view(live, mi, false)
	if v == nil {
		if !msg_steps_is_open(&live.messages[mi], false) do return 0
		v = to_view(live, mi, true) // opened before it was ever on screen
		v.t = 1
		to_step(app, live, v, w, 0)
	}
	return v.total
}

turn_open_height_key :: proc(key: u64, live: ^Store_Thread, mi: int) -> u64 {
	if len(views) == 0 do return key
	v := to_view(live, mi, false)
	if v == nil do return key
	return (key ~ u64(transmute(u32)v.total)) * 0x100000001b3 | 1
}

// `y`: under the reply's line.
turn_open_draw :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, mi: int, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	total := turn_open_h(app, live, mi, w)
	v := to_view(live, mi, false)
	if v == nil || total <= 0 do return total
	swap_big(&g, &v.tp)
	defer swap_big(&g, &v.tp)
	px, W := x - TP_OUT, w + 2 * TP_OUT
	top := y + WL_HEAD_GAP * v.t
	from := to_from(v)
	lead := from > 0 ? 1 : 0
	n := len(g.pages) - from + lead
	bots := make([]f32, n, context.temp_allocator)
	at: f32 = 0
	for i in 0 ..< n {
		at += TP_FOOT_H
		if i >= lead do if o := to_opened(v, g.pages[from + i - lead].key); o != nil do at += o.h
		bots[i] = top + at * v.t
	}
	quiet := mix_rgb(surface_color(th, 2), surface_color(th, 1), 0.22, 1)
	lit := surface_color(th, 2)
	lit[3] = 1
	over := !blocked && rect_contains(vp, mx, my)
	// From the last to the first: each lies on the one after it.
	for i := n - 1; i >= 0; i -= 1 {
		y0 := i > 0 ? bots[i - 1] : top
		y1 := bots[i]
		if y1 < vp.y || y0 > vp.y + vp.h do continue
		p: ^Tp_Page = i >= lead ? &g.pages[from + i - lead] : nil
		o := p != nil ? to_opened(v, p.key) : nil
		tp_r := skin_surface_radius(th, 2, TP_R)
		up := min(2 * tp_r, y0 - top)
		q0 := dl.count
		draw_rect(dl, Rect{px, y0 - up, W, max(2, y1 - y0 + up)}, o != nil && o.open ? lit : quiet, tp_r, th.border, 1)
		if v.t < 0.3 do for &q in dl.quads[q0:dl.count] do q.a *= v.t / 0.3
		q1 := dl.count
		row := Rect{px, y0, W, TP_FOOT_H}
		words := Rect{x, y0, w, TP_FOOT_H}
		can := p == nil || to_can_open(live, p, w)
		hov := over && v.t == 1 && can && rect_contains(row, mx, my)
		if p == nil {
			draw_text_centered_y(dl, fmt.tprintf(tp_say(app.locale, "%d earlier steps", "%d pasos anteriores", "前面 %d 步", "前の %d ステップ", "이전 단계 %d개"), from), x, words, 13, hov ? th.text : th.text_muted)
		} else {
			if o != nil && o.open do words.w = to_draw_actions(dl, app, live, p, words, vp, th, mx, my, blocked) - x
			else if len(p.media) > 0 do words.w -= step_thumbs_draw(dl, tp_kept(p), words, tp_media_key(p), th)
			tp_draw_words(dl, app, p, words, hov || o != nil && o.open, th)
		}
		body: Rect
		if o != nil && o.h > 15 {
			to_swap_body(o)
			g.pin, g.front = p.key, from + i - lead
			body = Rect{px, y0 + TP_FOOT_H, W, o.h}
			strip := tp_strip(p, W, o.h, TO_MEDIA_H)
			tp_draw_body(dl, live, p, Rect{px, y0 + TP_FOOT_H - 8, W - strip.used, o.h + 27}, th, 1, over ? mx : LAYER_AWAY, over ? my : LAYER_AWAY, v.t == 1)
			if strip.n > 0 do step_strip_draw(dl, tp_media(p), &strip, Rect{px + 1, y0 + TP_FOOT_H + 1, W - 2, o.h - 2}, TP_R - 1, true, tp_media_key(p), th)
			g.pin, g.front = -1, -1
			to_swap_body(o)
		}
		if v.t < 1 do for &q in dl.quads[q1:dl.count] do q.a *= clamp((v.t - 0.6) / 0.4, 0, 1) // once they have room
		if can && v.hit_n < len(v.hits) {
			v.hits[v.hit_n] = {r = row, body = body, key = p != nil ? p.key : -1}
			v.hit_n += 1
		}
	}
	return total
}

// At the end of an opened page's words. Where they start.
@(private = "file")
to_draw_actions :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, p: ^Tp_Page, r: Rect, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	d, ok := tool_detail_get(live.id, g.mi, p.last)
	rx := r.x + r.w + 6
	if !ok || p.ask do return rx
	hit := Tool_Drawer_Hit{thread_id = live.id, msg_idx = g.mi, step_idx = p.last, line_start = d.line_start}
	#partial switch p.kind {
	case .Edit, .Read:
		if p.kind == .Edit && len(live.cwd) > 0 {
			hit.kind = .Open_Changes
			rx = td_draw_action_link(dl, tp_say(app.locale, "Changes", "Cambios", "更改", "変更", "변경 사항"), rx, r.y, r.h, 12, th, mx, my, blocked, vp, hit)
		}
		if len(d.file_path) > 0 {
			hit.kind = .Open_File
			rx = td_draw_action_link(dl, tp_say(app.locale, "Open", "Abrir", "打开", "開く", "열기"), rx, r.y, r.h, 12, th, mx, my, blocked, vp, hit)
		}
	case .Web:
		if len(d.url) > 0 {
			hit.kind = .Open_Url
			rx = td_draw_action_link(dl, tp_say(app.locale, "Open", "Abrir", "打开", "開く", "열기"), rx, r.y, r.h, 12, th, mx, my, blocked, vp, hit)
		}
	case:
		if len(d.output) > 0 {
			hit.kind = .Copy_Out
			rx = td_draw_copy_btn(dl, rx, r.y, r.h, th, mx, my, blocked, vp, hit, app.elapsed_sec)
		}
	}
	return rx - 6
}

turn_open_event :: proc(app: ^App_State, live: ^Store_Thread, ev, cev: Event, vp: Rect) -> bool {
	if len(views) == 0 || live == nil || app.beh.overlay_count > 0 do return false
	#partial switch ev.kind {
	case .Scroll:
		for v in views do v.hold = false
		if abs(ev.dx) > abs(ev.dy) || !rect_contains(vp, ev.x, ev.y) do return false
		for v in views do for h in v.hits[:v.hit_n] {
			if h.body.h <= 0 || !rect_contains(h.body, cev.x, cev.y) do continue
			o := to_opened(v, h.key)
			if o == nil || o.full_max <= 0 do return false
			to := clamp(o.full_y - ev.dy, 0, o.full_max)
			if to == o.full_y do return false
			o.full_y = to
			return true
		}
	case .Mouse_Down:
		if !rect_contains(vp, ev.x, ev.y) do return false
		for h in g_tool_drawer_hits[:g_tool_drawer_hit_count] do if rect_contains(h.r, cev.x, cev.y) do return false // Copy, Open, Changes
		for v in views do for h in v.hits[:v.hit_n] {
			if h.body.h > 0 && rect_contains(h.body, cev.x, cev.y) do return true
			if !rect_contains(h.r, cev.x, cev.y) do continue
			if h.key < 0 {
				v.all = true
			} else if o := to_opened(v, h.key); o != nil {
				o.open = !o.open
			} else {
				free: ^To_Page
				for &s in v.open do if s.key < 0 {
					free = &s
					break
				}
				if free == nil do free = &v.open[0]
				free.key, free.open, free.h, free.full_y, free.full_max, free.body_key, free.body_id = h.key, true, 0, 0, 0, 0, -1
			}
			v.hold, v.hold_y, v.moving = true, ev.y, true
			chat_height_ui_rev_bump()
			chat_follow_hold(app, ev.y)
			return true
		}
	}
	return false
}

// For tests: where the pile is, and which page is in front.
turn_pages_test_pile :: proc() -> Rect {return g.pile_r}
turn_pages_test_more :: proc() -> Rect {return g.more_r}
turn_pages_test_front_h :: proc() -> f32 {return g.h}
turn_pages_test_text_h :: proc() -> f32 {return g.text_h}
turn_pages_test_front :: proc() -> int {return g.front >= 0 && g.front < len(g.pages) ? g.pages[g.front].key : -1}
turn_pages_test_rows :: proc() -> []Tp_Hit {return g.hit_n > 1 ? g.hits[1:g.hit_n] : nil} // under the front page, as last drawn
turn_pages_test_scrolled :: proc() -> f32 {return g.full_y}
turn_pages_test_proof :: proc() -> f32 {return g.proof_page.h}
turn_pages_test_answer :: proc() -> Rect {return g.answer_r}
// The opened steps on screen: how many, and where one of them is (-1: the earlier ones).
turn_open_test_rows :: proc(key := -2) -> (n: int, r: Rect) {
	for v in views do for h in v.hits[:v.hit_n] {
		n += 1
		if h.key == key do r = h.r
	}
	return
}
