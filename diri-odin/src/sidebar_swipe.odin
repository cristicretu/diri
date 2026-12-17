package diri

// Two-finger trackpad swipes on sidebar session rows (macOS; other platforms send no scroll phase,
// so this never starts there). Swipe right marks the row unread, or read if it is unread; swipe left
// settles it (moves a settled row back to the list, wakes a snoozed one). The row follows the
// fingers up to a stop just wide enough for the action's name, which shows in the gap it leaves and
// brightens at the stop: letting go there runs it, as does a flick past halfway that would have got
// there, and the trackpad taps when it gets there (a
// softer tap when pulled back off it). A direction with nothing to do rubber-bands and shows nothing.

// Scroll phase carried on .Scroll events (platform.h DIRI_SCROLL_PHASE_*). 0 = the platform does
// not say (mouse wheels, Linux, Windows).
Scroll_Phase :: enum i32 {
	None      = 0,
	Began     = 1,
	Changed   = 2,
	Ended     = 3,
	Cancelled = 4,
	Momentum  = 5,
	Notch     = 6, // a mouse wheel's click on macOS, eased by scroll_physics.odin
}

SB_SWIPE_DECIDE  :: f32(8)    // movement before the gesture picks an axis
SB_SWIPE_RATIO   :: f32(1.5)  // horizontal must beat vertical by this much to be a swipe
SB_SWIPE_MIN     :: f32(56)   // shortest stop: a short name still takes a deliberate swipe
SB_SWIPE_PAD     :: f32(14)   // the name's inset from the row edge, and its gap to the row
SB_SWIPE_SLACK   :: f32(12)   // travel past the stop that is remembered: a lift's jitter keeps it
SB_SWIPE_FLICK_S :: f32(0.1)  // a release carries on this long at the speed it left with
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
	Mark_Read,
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
	travel:    f32,          // all of it, past a stop too: what `vel` samples
	vel:       Pointer_Velocity,
	stop_l:    f32,          // the row's furthest travel and commit point each way (0 = no action)
	stop_r:    f32,
	armed:     bool,         // at a stop: letting go runs the action
	off:       Spring,       // drawn offset: follows raw while swiping, springs home after
	shown_idx:    int,          // row the offset belongs to while it springs home (-1 = none)
	ate:          bool,         // this gesture was a swipe: swallow its momentum too
	preview_hold: f32,          // > 0 while a clicked tip nudges a row to demonstrate the swipe
}

// ── Pure decisions (sidebar_swipe_tests.odin) ───────────────────────────────

// Which axis a gesture takes once it has moved far enough. Returns .Deciding until then.
sb_swipe_decide :: proc(acc_x, acc_y: f32, over_row: bool) -> Sb_Swipe_Mode {
	if abs(acc_x) + abs(acc_y) < SB_SWIPE_DECIDE do return .Deciding
	if over_row && abs(acc_x) > abs(acc_y) * SB_SWIPE_RATIO do return .Swiping
	return .Scrolling
}

// Where the row stops for an action whose name is `label_w` wide: the name fits in the gap, and at
// most half the row moves, so the title stays readable.
sb_swipe_stop :: proc(label_w, row_w: f32) -> f32 {
	return min(max(label_w + 2 * SB_SWIPE_PAD, SB_SWIPE_MIN), max(row_w, 1) * 0.5)
}

// Finger travel after a move of `dx`. Past a stop it is kept only up to SB_SWIPE_SLACK, so pulling
// back moves the row again at once.
sb_swipe_follow :: proc(raw, dx, stop_l, stop_r: f32) -> f32 {
	r := raw + dx
	if stop_r > 0 do r = min(r, stop_r + SB_SWIPE_SLACK)
	if stop_l > 0 do r = max(r, -stop_l - SB_SWIPE_SLACK)
	return r
}

// Drawn offset for finger travel `raw`: 1:1 toward a direction with an action up to its stop, where
// it holds; rubber-banded toward one without.
sb_swipe_visual :: proc(raw, stop_l, stop_r: f32) -> f32 {
	if raw > 0 do return stop_r > 0 ? min(raw, stop_r) : raw * SB_SWIPE_RUBBER
	return stop_l > 0 ? max(raw, -stop_l) : raw * SB_SWIPE_RUBBER
}

// The action a release at drawn offset `off` runs (None = spring back).
sb_swipe_commit :: proc(off, stop_l, stop_r: f32, left, right: Sb_Swipe_Act) -> Sb_Swipe_Act {
	if stop_r > 0 && off >= stop_r do return right
	if stop_l > 0 && off <= -stop_l do return left
	return .None
}

// The action a release at finger travel `raw`, moving at `vel` points a second, runs. At a stop it is
// that stop's. Short of one, a flick that would have reached it counts, from halfway there on.
sb_swipe_release :: proc(raw, vel, stop_l, stop_r: f32, left, right: Sb_Swipe_Act) -> Sb_Swipe_Act {
	if act := sb_swipe_commit(raw, stop_l, stop_r, left, right); act != .None do return act
	to := raw + vel * SB_SWIPE_FLICK_S
	if stop_r > 0 && raw >= stop_r * 0.5 && to >= stop_r do return right
	if stop_l > 0 && raw <= -stop_l * 0.5 && to <= -stop_l do return left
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
	if app.agents[idx].unread != .No do right = .Mark_Read
	else if status_can_mark_unread(app, idx) do right = .Mark_Unread
	return
}

sb_swipe_label_pt :: proc(sm: Size_Metrics) -> f32 {
	return sm.body_pt - 1
}

sb_swipe_stop_for :: proc(app: ^App_State, act: Sb_Swipe_Act, row_w: f32) -> f32 {
	if act == .None do return 0
	return sb_swipe_stop(measure_text(sb_swipe_label(app, act), sb_swipe_label_pt(size_metrics(app.size_tier)), .Medium), row_w)
}

sb_swipe_label :: proc(app: ^App_State, act: Sb_Swipe_Act) -> string {
	switch act {
	case .Mark_Unread:
		return tr(app.locale, .Ctx_Mark_Unread)
	case .Mark_Read:
		return tr(app.locale, .Ctx_Mark_Read)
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
	if act != .None do feature_tips_mark_used(.Sidebar_Swipe)
	switch act {
	case .Mark_Unread:
		status_mark_unread(app, idx)
	case .Mark_Read:
		mark_agent_seen(app, idx)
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
	case .None, .Notch:
		return false
	case .Momentum:
		return s.ate
	case .Began:
		s.mode, s.idx, s.acc_x, s.acc_y, s.raw, s.ate, s.armed, s.preview_hold = .Scrolling, -1, 0, 0, 0, false, false, 0
		s.travel = 0
		vel_reset(&s.vel)
		if !list_ok || !rect_contains(sg.list_vp_r, ev.x, ev.y) || sb_drag_active(&app.sb_drag) do return false
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			if row.kind != .Agent || !rect_contains(row.r, ev.x, ev.y) do continue
			s.idx = row.agent_idx
			s.left, s.right = sb_swipe_acts(app, s.idx, sg.sbg.meta[ri].section)
			s.stop_l, s.stop_r = sb_swipe_stop_for(app, s.left, row.r.w), sb_swipe_stop_for(app, s.right, row.r.w)
			s.mode = .Deciding
			break
		}
		fallthrough
	case .Changed:
		s.travel += ev.dx
		vel_push(&s.vel, s.travel, 0, event_time(ev))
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
			s.raw = sb_swipe_follow(0, s.acc_x, s.stop_l, s.stop_r)
			if s.shown_idx != s.idx do s.off = spring_init(0)
			s.shown_idx = s.idx
		case .Swiping:
			s.raw = sb_swipe_follow(s.raw, ev.dx, s.stop_l, s.stop_r)
		}
		v := sb_swipe_visual(s.raw, s.stop_l, s.stop_r)
		s.off.value, s.off.target, s.off.vel = v, v, 0
		// haptics.odin: one tap reaching a stop, a softer one leaving it; a trackpad swipe is the finger.
		if armed := sb_swipe_commit(v, s.stop_l, s.stop_r, s.left, s.right) != .None; armed != s.armed {
			s.armed = armed
			haptic(armed ? .Generic : .Alignment)
		}
		return true
	case .Ended, .Cancelled:
		was := s.mode
		s.mode = .Idle
		if was != .Swiping do return false
		act := Sb_Swipe_Act.None
		if Scroll_Phase(ev.phase) == .Ended {
			v, _ := vel_at(&s.vel, event_time(ev))
			act = sb_swipe_release(s.raw, v, s.stop_l, s.stop_r, s.left, s.right)
			if act != .None && !s.armed do haptic(.Generic) // a flick never felt the stop
		}
		s.armed = false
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

// Demonstrates the swipe on the active (or first) sidebar row without changing session state:
// slides left to reveal "Settle", holds briefly, then springs home.
sb_swipe_preview :: proc(app: ^App_State) {
	idx := (app.active_agent >= 0 && app.active_agent < app.agent_count) ? app.active_agent : (app.agent_count > 0 ? 0 : -1)
	if idx < 0 do return
	if !app.sidebar_open {
		app.sidebar_open = true
		app.sidebar_open_sp.target = 1.0
	}
	if sb_swipe_reduce_motion() do return
	s := &app.sb_swipe
	row_w := max(f32(140.0), app.sidebar_width - 24.0)
	s.mode = .Idle
	s.idx = idx
	s.shown_idx = idx
	s.left, s.right = .Settle, .Mark_Unread
	s.stop_l = sb_swipe_stop_for(app, s.left, row_w)
	s.stop_r = sb_swipe_stop_for(app, s.right, row_w)
	s.off = spring_init(0)
	s.off.target = -s.stop_l
	s.preview_hold = 0.72
}

// Springs a released row home (and returns a previewed row after its beat). Returns true while it moves.
sb_swipe_tick :: proc(app: ^App_State, dt: f32) -> bool {
	s := &app.sb_swipe
	if s.mode == .Swiping do return false
	if s.shown_idx < 0 do return false
	if s.preview_hold > 0 {
		s.preview_hold -= clamp(dt, 0, 0.05)
		_ = spring_step(&s.off, dt, 0.20, eps = SPRING_EPS_PX)
		if s.preview_hold <= 0 {
			s.preview_hold = 0
			s.off.target = 0
		}
		return true
	}
	if !spring_step(&s.off, dt, 0.18, eps = SPRING_EPS_PX) {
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
	pt := sb_swipe_label_pt(sm)
	w := measure_text(label, pt, .Medium)
	x := off > 0 ? r.x + SB_SWIPE_PAD : r.x + r.w - SB_SWIPE_PAD - w
	col := abs(off) >= (off > 0 ? s.stop_r : s.stop_l) ? th.text : th.text_muted
	draw_text_centered_y(dl, label, x, r, pt, col, .Medium)
}
