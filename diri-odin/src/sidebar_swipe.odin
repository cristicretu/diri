package diri

import "core:hash"
import "core:math"

// Two-finger trackpad swipes on sidebar session rows (macOS; other platforms send no scroll phase,
// so this never starts there). Swipe right marks the row unread, or read if it is unread; swipe left
// closes it (opens a closed one again). The row follows the
// fingers up to a stop just wide enough for the action's name, which shows in the gap it leaves and
// brightens at the stop: letting go there runs it, as does a flick past halfway that would have got
// there, and the trackpad taps when it gets there (a
// softer tap when pulled back off it). A direction with nothing to do rubber-bands and shows nothing.
//
// With spaces (spaces.odin) the same swipe reaches further, and how fast it goes says what it is about.
// Slow, it is about the chat, as above; the two sides stop equally far out. Pulled on, the list comes in
// under the row, which waits for its place in it, and past SB_SWIPE_OVER the swipe is about the space: a
// second tap, and the word goes out. Fast, it is about the space from the first points on: the whole list
// goes along, and no gap opens and no word shows on the way. Coming to rest short of the space, the list
// goes home and leaves the row at its word. All of it follows the fingers and goes back with them, and what
// shows when they leave is what happens (sb_swipe_ends). Where there is no space that way the list only
// gives a little: going on past the last one must not close a chat.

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
SB_SWIPE_HOLD    :: f32(32)   // pull at the stop before the page comes along
SB_SWIPE_GIVE    :: f32(0.12) // how much of that pull the row still follows
SB_SWIPE_GAIN    :: f32(1.5)  // the page then makes up for its late start; never faster than this
SB_SWIPE_OVER    :: f32(12)   // pull with the page before the swipe is the space's
SB_SWIPE_BACK    :: f32(10)   // and back by this much before it is the chat's again
SB_SWIPE_QUICK   :: f32(450)  // points a second: from here on the whole list goes along
SB_SWIPE_CALM    :: f32(250)  // and below this it is the chat's again, unless it had reached the space
SB_SWIPE_SPEED_S :: f32(0.016) // the speed on the way is smoothed over this long
SB_SWIPE_STILL_S :: f32(0.045) // no word from the fingers for this long: they rest
SB_SWIPE_READ    :: f32(32)   // the gap before its word starts to show
SB_SWIPE_HOME    :: f32(0.18) // seconds a row takes home
SB_SWIPE_FAST    :: f32(550)  // points a second: a flick, unless the word had been lit for a while
SB_SWIPE_THROWN  :: f32(900)  // a flick whatever was lit
SB_SWIPE_LIT_S   :: f32(0.12)
SB_SWIPE_CARRY   :: f32(250)  // up to this speed a release close to the stop still gets there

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
	Close,
	Reopen,
}

Sb_Swipe :: struct {
	mode:      Sb_Swipe_Mode,
	idx:       int,          // agent row being swiped
	who:       u64,          // and whose it is: rows come and go while the fingers are down
	left:      Sb_Swipe_Act, // what a left swipe does (fingers move left, row slides left)
	right:     Sb_Swipe_Act,
	acc_x:     f32,          // movement while deciding
	acc_y:     f32,
	raw:       f32,          // finger travel since the swipe locked
	travel:    f32,          // all of it, past a stop too: what `vel` samples
	vel:       Pointer_Velocity,
	stop_l:    f32,          // the row's furthest travel and commit point each way (0 = no action)
	stop_r:    f32,
	spaces:    bool,         // there are spaces: the swipe goes on past the stops
	over:      bool,         // it is about the space now
	lit_at:    f64,          // when it came to the stop
	quick:     bool,         // fast: the whole list goes along
	gone:      bool,         // and it has been as far as the space: the list keeps to the fingers from there on
	speed:     f32,          // points a second, on the way
	at:        f64,          // the last event's time
	still:     f32,          // seconds without one
	page:      f32,          // how far the list has come, without a sign
	slip:      Spring,       // of it, what is on its way home after the fingers slowed
	lag:       Spring,       // and what the row still has to go to its place at the word
	word:      Spring,       // 0..1: how much of the action's name shows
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

// With spaces: how far the page has come for finger travel `raw` past a stop at `stop`. `open`: there is a
// space that way; without one it only gives.
sb_swipe_page :: proc(raw, stop, page_w: f32, open: bool) -> f32 {
	d := max(0, abs(raw) - stop - SB_SWIPE_HOLD) * SB_SWIPE_GAIN
	if lean := SB_SWIPE_OVER * SB_SWIPE_GAIN; !open && d > lean do d = lean + (d - lean) * SPACES_RUBBER
	return raw < 0 ? -min(d, page_w) : min(d, page_w)
}

// And where the row then stands on that page. On screen it waits until its place has come.
sb_swipe_on_page :: proc(raw, stop, page: f32) -> f32 {
	d := abs(raw)
	if d > stop do d = max(0, stop + min(d - stop, SB_SWIPE_HOLD) * SB_SWIPE_GIVE - abs(page))
	return raw < 0 ? -d : d
}

Sb_Swipe_End :: enum u8 {
	Home,  // nothing
	Chat,  // its action that way
	Space,
}

// With spaces: what a release at finger travel `raw`, moving at `vel` points a second, does. `lit_s`: how
// long the word had been lit. `quick`: the list was going along with the fingers.
sb_swipe_ends :: proc(raw, vel, lit_s, stop: f32, over, quick: bool) -> Sb_Swipe_End {
	d, v := abs(raw), raw < 0 ? -vel : vel // v: on the way it was going
	if over do return v > -SB_SWIPE_FAST ? .Space : .Home
	if v <= -SB_SWIPE_FAST do return .Home // thrown back
	if quick { // no word was showing: never the chat's
		return v > 0 && (d >= stop || d + v * SPACES_PROJECT >= stop + SB_SWIPE_HOLD + SB_SWIPE_OVER) ? .Space : .Home
	}
	fast := v >= SB_SWIPE_FAST
	if d >= stop && (!fast || lit_s >= SB_SWIPE_LIT_S && v < SB_SWIPE_THROWN) do return .Chat
	if fast do return d + v * SPACES_PROJECT >= stop + SB_SWIPE_HOLD + SB_SWIPE_OVER ? .Space : .Home
	return d >= stop * 0.75 && v < SB_SWIPE_CARRY && d + v * SB_SWIPE_FLICK_S >= stop ? .Chat : .Home
}

// ── App side ────────────────────────────────────────────────────────────────

sb_swipe_acts :: proc(app: ^App_State, idx: int, sec: Sbg_Section) -> (left, right: Sb_Swipe_Act) {
	#partial switch sec {
	case .Settled, .Archived:
		left = .Reopen
	case:
		left = .Close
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
	if spaces_on() do #partial switch act { // a word: the page is not far behind
	case .Mark_Unread: return SPACES_STRINGS[app.locale][.Unread]
	case .Mark_Read:   return SPACES_STRINGS[app.locale][.Read]
	}
	switch act {
	case .Mark_Unread:
		return tr(app.locale, .Ctx_Mark_Unread)
	case .Mark_Read:
		return tr(app.locale, .Ctx_Mark_Read)
	case .Close:
		return tr(app.locale, .Sbg_Close)
	case .Reopen:
		return tr(app.locale, .Sbg_Ctx_Unsettle)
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
	case .Close:
		sbc_close_one(app, idx)
	case .Reopen:
		sbg_reopen(app, idx)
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
		if !list_ok || !sbg_list_hit(sg, ev.x, ev.y) || sb_drag_active(&app.sb_drag) do return false
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			if row.kind != .Agent || !rect_contains(row.r, ev.x, ev.y) do continue
			s.idx = row.agent_idx
			s.who = sb_swipe_who(app, s.idx)
			s.left, s.right = sb_swipe_acts(app, s.idx, sg.sbg.meta[ri].section)
			s.stop_l, s.stop_r = sb_swipe_stop_for(app, s.left, row.r.w), sb_swipe_stop_for(app, s.right, row.r.w)
			s.spaces, s.over, s.word = spaces_on(), false, spring_init(spaces_on() ? 0 : 1)
			s.quick, s.gone, s.speed, s.page, s.slip, s.lag = false, false, 0, 0, spring_init(0), spring_init(0)
			s.at, s.still = event_time(ev), 0
			if s.spaces && s.stop_l > 0 && s.stop_r > 0 do s.stop_l, s.stop_r = max(s.stop_l, s.stop_r), max(s.stop_l, s.stop_r)
			s.mode = .Deciding
			break
		}
		fallthrough
	case .Changed:
		if s.mode == .Swiping do sb_swipe_keep(app)
		s.travel += ev.dx
		if now := event_time(ev); now > s.at {
			dt := max(f32(now - s.at), 1.0 / 240)
			s.speed += (ev.dx / dt - s.speed) * (1 - math.exp(-dt / SB_SWIPE_SPEED_S))
			s.at = now
		}
		s.still = 0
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
			if s.spaces && (s.acc_x < 0 ? s.stop_l : s.stop_r) == 0 { // nothing to do to the chat that way: the page's, as beside a row
				s.mode = .Idle
				spaces_take(s.acc_x, s.travel, s.vel)
				return true
			}
			if s.shown_idx != s.idx do s.off = spring_init(0)
			s.shown_idx = s.idx
			if s.spaces {
				sb_swipe_pull(app, s.acc_x, event_time(ev))
				return true
			}
			s.raw = sb_swipe_follow(0, s.acc_x, s.stop_l, s.stop_r)
		case .Swiping:
			if s.spaces {
				sb_swipe_pull(app, s.raw + ev.dx, event_time(ev))
				return true
			}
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
		sb_swipe_keep(app)
		act := Sb_Swipe_Act.None
		if s.spaces {
			end, v := Sb_Swipe_End.Home, f32(0)
			if Scroll_Phase(ev.phase) == .Ended {
				v, _ = vel_at(&s.vel, event_time(ev))
				end = sb_swipe_ends(s.raw, v, s.armed ? f32(event_time(ev) - s.lit_at) : 0, s.raw < 0 ? s.stop_l : s.stop_r, s.over, s.quick)
			}
			if end == .Space && !s.over do haptic(.Alignment) // a flick never felt it
			if end == .Chat {
				spaces_led(app, g_spaces.raw, false) // on its own page, also when the list was still on its way home
				act = s.raw < 0 ? s.left : s.right
				if !s.armed do haptic(.Generic)
			}
			if end == .Space do s.word.target = 0
			spaces_let_go(app, end != .Space ? 0 : s.raw < 0 ? 1 : -1, v)
		} else if Scroll_Phase(ev.phase) == .Ended {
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

// With spaces: the fingers have come `raw` points, at `now`.
@(private = "file")
sb_swipe_pull :: proc(app: ^App_State, raw: f32, now: f64, drawing := false) {
	s := &app.sb_swipe
	was := s.raw
	stop, by := s.stop_r, -1
	if raw < 0 do stop, by = s.stop_l, 1
	if stop == 0 { // turned round, to where there is nothing
		s.raw = 0
	} else {
		open, w := spaces_beside(by), max(g_spaces.page_w, 1)
		far := stop + SB_SWIPE_HOLD + (open ? w / SB_SWIPE_GAIN : SB_SWIPE_OVER * 6)
		s.raw = clamp(raw, -far, far)
	}
	d := abs(s.raw)
	edge := stop + SB_SWIPE_HOLD + SB_SWIPE_OVER
	if s.raw * was < 0 do s.quick, s.gone, s.page, s.slip, s.lag = false, false, 0, spring_init(0), spring_init(0) // turned round
	came := s.raw * was < 0 ? d : d - abs(was)
	speed := s.raw < 0 ? -s.speed : s.speed
	home := abs(sb_swipe_page(s.raw, stop, g_spaces.page_w, spaces_beside(by)))
	slowed := false
	if !s.quick && !s.over && speed >= SB_SWIPE_QUICK {
		s.quick, s.lag = true, spring_init(0)
	} else if s.quick && !s.gone && d < edge && speed < SB_SWIPE_CALM {
		s.quick, slowed = false, true
		s.slip = spring_init(s.page - home)
		s.slip.target = 0
		if sb_swipe_reduce_motion() do s.slip = spring_init(0)
	}
	if s.quick && d >= edge do s.gone = true
	v: f32
	if s.quick { // the list makes up for the little it was behind by, and then keeps to the fingers
		to := spaces_beside(by) ? min(d, g_spaces.page_w) : d * SPACES_RUBBER
		s.page = min(to, s.page + SB_SWIPE_GAIN * max(came, 0))
		v = spaces_beside(by) ? d - s.page : max(0, min(abs(s.off.value) - max(came, 0), d - s.page))
	} else {
		s.page = home + s.slip.value
		v = abs(sb_swipe_on_page(s.raw, stop, s.page))
		if d <= stop do v = max(0, d - s.page)
		if slowed && !sb_swipe_reduce_motion() {
			s.lag = spring_init(abs(s.off.value) - v)
			s.lag.target = 0
		}
		v = max(0, v + s.lag.value)
	}
	over := stop > 0 && d >= (s.over ? edge - SB_SWIPE_BACK : edge)
	armed := stop > 0 && d >= stop && !over && !s.quick
	if over != s.over {
		haptic(.Alignment)
	} else if armed != s.armed {
		haptic(armed ? .Generic : .Alignment)
	}
	if armed && !s.armed do s.lit_at = now
	s.over, s.armed = over, armed
	s.word.target = !over && !s.quick && (d >= SB_SWIPE_READ || s.word.target == 1 && d > 0) ? 1 : 0
	if sb_swipe_reduce_motion() do s.word = spring_init(s.word.target)
	if s.raw < 0 do v = -v
	s.off.value, s.off.target, s.off.vel = v, v, 0
	spaces_led(app, s.raw < 0 ? -s.page : s.page, over || s.quick || s.page - home > 0.5, drawing)
}

@(private = "file")
sb_swipe_who :: proc(app: ^App_State, idx: int) -> u64 {
	return hash.fnv64a(transmute([]u8)agent_id(&app.agents[idx]))
}

// Finds the swiped chat again when the chats before it came or went. Gone itself, nothing is swiped.
@(private = "file")
sb_swipe_keep :: proc(app: ^App_State) {
	s := &app.sb_swipe
	if s.idx < 0 || s.idx < app.agent_count && sb_swipe_who(app, s.idx) == s.who do return
	s.idx, s.shown_idx = -1, -1
	for i in 0 ..< app.agent_count do if sb_swipe_who(app, i) == s.who {
		s.idx, s.shown_idx = i, i
		break
	}
}

sb_swipe_reduce_motion :: proc() -> bool {
	when ODIN_TEST {
		return false
	} else {
		return diri_os_reduce_motion()
	}
}

// Demonstrates the swipe on the active (or first) sidebar row without changing session state:
// slides left to reveal "Close", holds briefly, then springs home.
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
	s.left, s.right = .Close, .Mark_Unread
	s.stop_l = sb_swipe_stop_for(app, s.left, row_w)
	s.stop_r = sb_swipe_stop_for(app, s.right, row_w)
	s.off = spring_init(0)
	s.off.target = -s.stop_l
	s.preview_hold = 0.72
}

// Springs a released row home (and returns a previewed row after its beat). Returns true while it moves.
sb_swipe_tick :: proc(app: ^App_State, dt: f32) -> bool {
	s := &app.sb_swipe
	word := spring_step(&s.word, dt, 0.12)
	if s.mode == .Swiping {
		sb_swipe_keep(app)
		if !s.spaces do return word
		// Fingers at rest send nothing, so it is the frames that see them stop.
		s.still += min(dt, 1.0 / 60)
		rest := s.quick && !s.gone
		if rest && s.still >= SB_SWIPE_STILL_S do s.speed = 0
		going := s.slip.value != 0 || s.lag.value != 0
		slip := spring_step(&s.slip, dt, 0.16, eps = SPRING_EPS_PX)
		slip |= spring_step(&s.lag, dt, 0.16, eps = SPRING_EPS_PX)
		if rest && s.speed == 0 || going do sb_swipe_pull(app, s.raw, s.at + f64(s.still), drawing = true)
		return word || rest || slip
	}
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
	if !spring_step(&s.off, dt, SB_SWIPE_HOME, eps = SPRING_EPS_PX) {
		s.shown_idx = -1
		return word
	}
	return true
}

// Offset to draw agent row `idx` at (0 for every row but the swiped one).
sb_swipe_offset :: proc(app: ^App_State, idx: int) -> f32 {
	s := &app.sb_swipe
	if s.shown_idx != idx || idx < 0 do return 0
	return s.off.value
}

// Whether row `idx` is under the fingers: also while it stands still on a list that moves with them.
sb_swipe_holds :: proc(app: ^App_State, idx: int) -> bool {
	s := &app.sb_swipe
	return s.spaces && s.mode == .Swiping && s.shown_idx == idx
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
	if s.spaces do col = dim(col, clamp(s.word.value, 0, 1))
	draw_text_centered_y(dl, label, x, r, pt, col, .Medium)
}
