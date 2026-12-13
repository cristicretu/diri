package diri

// Two-finger trackpad swipes on sidebar session rows (macOS; other platforms send no scroll phase,
// so this never starts there). Swipe right marks the row unread; swipe left settles it (moves a
// settled row back to the list, wakes a snoozed one). The row follows the fingers; the action's
// name shows in the gap it leaves and darkens once letting go would run it. A direction with
// nothing to do rubber-bands and shows nothing.

// Scroll phase carried on .Scroll events (platform.h DIRI_SCROLL_PHASE_*). 0 = the platform does
// not say (mouse wheels, Linux, Windows).
Scroll_Phase :: enum i32 {
	None      = 0,
	Began     = 1,
	Changed   = 2,
	Ended     = 3,
	Cancelled = 4,
	Momentum  = 5,
}

SB_SWIPE_DECIDE  :: f32(8)    // movement before the gesture picks an axis
SB_SWIPE_RATIO   :: f32(1.5)  // horizontal must beat vertical by this much to be a swipe
SB_SWIPE_COMMIT  :: f32(80)   // release past this (or 35% of the row) runs the action
SB_SWIPE_RUBBER  :: f32(0.18) // resistance in a direction with no action

Sb_Swipe_Mode :: enum u8 {
	Idle,     // no gesture
	Deciding, // fingers down over a row, axis not picked yet
	Swiping,  // horizontal: the row follows, the list does not scroll
	Scrolling, // vertical, or not over a row: ordinary scrolling
}

Sb_Swipe_Act :: enum u8 {
	None,
	Mark_Unread,
	Settle,
	Unsettle,
	Wake,
}

Sb_Swipe :: struct {
	mode:      Sb_Swipe_Mode,
	idx:       int,          // agent row being swiped
	left:      Sb_Swipe_Act, // what a left swipe does (fingers move left, row slides left)
	right:     Sb_Swipe_Act,
	acc_x:     f32,          // movement while deciding
	acc_y:     f32,
	raw:       f32,          // finger travel since the swipe locked
	row_w:     f32,
	off:       Spring,       // drawn offset: follows raw while swiping, springs home after
	shown_idx: int,          // row the offset belongs to while it springs home (-1 = none)
	ate:       bool,         // this gesture was a swipe: swallow its momentum too
}

// ── Pure decisions (sidebar_swipe_tests.odin) ───────────────────────────────

// Which axis a gesture takes once it has moved far enough. Returns .Deciding until then.
sb_swipe_decide :: proc(acc_x, acc_y: f32, over_row: bool) -> Sb_Swipe_Mode {
	if abs(acc_x) + abs(acc_y) < SB_SWIPE_DECIDE do return .Deciding
	if over_row && abs(acc_x) > abs(acc_y) * SB_SWIPE_RATIO do return .Swiping
	return .Scrolling
}

// Drawn offset for finger travel `raw`: 1:1 toward a direction with an action (stopping at the row
// width), rubber-banded toward one without.
sb_swipe_visual :: proc(raw: f32, can_left, can_right: bool, row_w: f32) -> f32 {
	lo := can_left ? -row_w : 0
	hi := can_right ? row_w : 0
	return rubber_band_axis(raw, lo, hi, SB_SWIPE_RUBBER)
}

sb_swipe_threshold :: proc(row_w: f32) -> f32 {
	return min(SB_SWIPE_COMMIT, max(row_w, 1) * 0.35)
}

// The action a release at drawn offset `off` runs (None = spring back).
sb_swipe_commit :: proc(off, row_w: f32, left, right: Sb_Swipe_Act) -> Sb_Swipe_Act {
	t := sb_swipe_threshold(row_w)
	if off >= t do return right
	if off <= -t do return left
	return .None
}

// ── App side ────────────────────────────────────────────────────────────────

sb_swipe_acts :: proc(app: ^App_State, idx: int, sec: Sbg_Section) -> (left, right: Sb_Swipe_Act) {
	#partial switch sec {
	case .Settled, .Archived:
		left = .Unsettle
	case .Snoozed:
		left = .Wake
	case:
		left = .Settle
	}
	if status_can_mark_unread(app, idx) do right = .Mark_Unread
	return
}

sb_swipe_label :: proc(app: ^App_State, act: Sb_Swipe_Act) -> string {
	switch act {
	case .Mark_Unread:
		return tr(app.locale, .Ctx_Mark_Unread)
	case .Settle:
		return tr(app.locale, .Sbg_Ctx_Settle)
	case .Unsettle:
		return tr(app.locale, .Sbg_Ctx_Unsettle)
	case .Wake:
		return tr(app.locale, .Sbg_Ctx_Wake)
	case .None:
	}
	return ""
}

sb_swipe_run :: proc(app: ^App_State, idx: int, act: Sb_Swipe_Act) {
	if idx < 0 || idx >= app.agent_count do return
	switch act {
	case .Mark_Unread:
		status_mark_unread(app, idx)
	case .Settle:
		sbg_settle(app, idx, true)
	case .Unsettle:
		sbg_unsettle(app, idx, true)
	case .Wake:
		sbg_wake(app, idx, true)
	case .None:
	}
}

// Feeds one scroll event to the swipe. Returns true when the event belongs to a swipe and must
// not scroll anything. `list_ok`: the sidebar list takes input and nothing covers it.
sb_swipe_event :: proc(app: ^App_State, sg: ^Sidebar_Geom, ev: Event, list_ok: bool) -> bool {
	s := &app.sb_swipe
	switch Scroll_Phase(ev.phase) {
	case .None:
		return false
	case .Momentum:
		return s.ate
	case .Began:
		s.mode, s.idx, s.acc_x, s.acc_y, s.raw, s.ate = .Scrolling, -1, 0, 0, 0, false
		if !list_ok || !rect_contains(sg.list_vp_r, ev.x, ev.y) || app.sb_drag.active do return false
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			if row.kind != .Agent || !rect_contains(row.r, ev.x, ev.y) do continue
			s.idx = row.agent_idx
			s.row_w = row.r.w
			s.left, s.right = sb_swipe_acts(app, s.idx, sg.sbg.meta[ri].section)
			s.mode = .Deciding
			break
		}
		fallthrough
	case .Changed:
		switch s.mode {
		case .Idle, .Scrolling:
			return false
		case .Deciding:
			// Undecided movement still scrolls the list: a vertical gesture never waits.
			s.acc_x += ev.dx
			s.acc_y += ev.dy
			s.mode = sb_swipe_decide(s.acc_x, s.acc_y, true)
			if s.mode != .Swiping do return false
			s.ate = true
			s.raw = s.acc_x
			if s.shown_idx != s.idx do s.off = spring_init(0)
			s.shown_idx = s.idx
		case .Swiping:
			s.raw += ev.dx
		}
		v := sb_swipe_visual(s.raw, s.left != .None, s.right != .None, s.row_w)
		s.off.value, s.off.target, s.off.vel = v, v, 0
		return true
	case .Ended, .Cancelled:
		was := s.mode
		s.mode = .Idle
		if was != .Swiping do return false
		act := Scroll_Phase(ev.phase) == .Ended ? sb_swipe_commit(s.off.value, s.row_w, s.left, s.right) : .None
		s.off.target = 0
		if sb_swipe_reduce_motion() do s.off = spring_init(0)
		sb_swipe_run(app, s.idx, act)
		return true
	}
	return false
}

sb_swipe_reduce_motion :: proc() -> bool {
	when ODIN_TEST {
		return false
	} else {
		return diri_os_reduce_motion()
	}
}

// Springs a released row home. Returns true while it moves.
sb_swipe_tick :: proc(app: ^App_State, dt: f32) -> bool {
	s := &app.sb_swipe
	if s.mode == .Swiping do return false
	if s.shown_idx < 0 do return false
	if !spring_step(&s.off, dt, 0.18) {
		s.shown_idx = -1
		return false
	}
	return true
}

// Offset to draw agent row `idx` at (0 for every row but the swiped one).
sb_swipe_offset :: proc(app: ^App_State, idx: int) -> f32 {
	s := &app.sb_swipe
	if s.shown_idx != idx || idx < 0 do return 0
	return s.off.value
}

// Draws the action name in the gap a swiped row leaves. `r` is the row's resting rect.
sb_swipe_draw_gap :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, off: f32, th: ^Theme, sm: Size_Metrics) {
	s := &app.sb_swipe
	act := off > 0 ? s.right : s.left
	if act == .None || abs(off) < 1 do return
	label := sb_swipe_label(app, act)
	gap := off > 0 ? Rect{r.x, r.y, off, r.h} : Rect{r.x + r.w + off, r.y, -off, r.h}
	old := clip_push(dl, gap)
	defer dl.clip = old
	pt := sm.body_pt - 1
	w := measure_text(label, pt, .Medium)
	x := off > 0 ? r.x + 14 : r.x + r.w - 14 - w
	col := abs(off) >= sb_swipe_threshold(r.w) ? th.text : th.text_muted
	draw_text_centered_y(dl, label, x, r, pt, col, .Medium)
}
