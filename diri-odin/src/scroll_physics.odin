package diri

import "core:math"

// How a Scroll_Area answers the trackpad and the mouse wheel.
//
// `offset` never leaves 0 ..< content - view. Past an end, the trackpad stretches `over` instead: the
// view draws at scroll_shown(sa) and everything else (clamps, anchors, following, saved places) goes
// on reading `offset`. Platforms that send no scroll phase never stretch; neither does Reduce Motion.
//
// The shape is UIKit's and AppKit's: resistance that grows with the pull, and an exponential return
// (about 0.99 per ms, not a spring), which a fling arriving at the end starts with its own speed.

SCROLL_PULL        :: f32(0.55)  // share of the finger's travel that shows, at the start of a pull
SCROLL_RETURN_RATE :: f32(12.5)  // 1/s
SCROLL_FLING_SHARE :: f32(0.31)  // how much of a fling's speed goes into the bounce
SCROLL_FLING_MAX   :: f32(5000)  // pt/s
SCROLL_NOTCH_RATE  :: f32(22.0)  // 1/s: a wheel notch is 95% done in 136 ms
SCROLL_NOTCH_FIRST :: f32(1.0 / 120.0) // moved in the frame the notch arrives, so it never feels late

Scroll_Held :: struct {
	pull: f32, // finger travel past the end, before the resistance
}
Scroll_Return :: struct {
	from, vel, t: f32,
	hit:          f32, // a fling's movement in the frame it reached the end: its speed once dt is known
}
Scroll_Spent :: struct {} // the fling has bounced: what is left of its momentum moves nothing
Scroll_Stretch :: union { // nil: at rest
	Scroll_Held,
	Scroll_Return,
	Scroll_Spent,
}

// Fingers on the trackpad now. A lift can be delivered to another view than the one being pulled (the
// pointer moved, a menu opened), so a pull ends by this and not by its own Ended event.
g_scroll_fingers: bool

scroll_frame_begin :: proc(events: []Event) {
	for &ev in events do if ev.kind == .Scroll {
		p := Scroll_Phase(ev.phase)
		g_scroll_fingers = p == .Began || p == .Changed
	}
}

// Where the content is drawn.
scroll_shown :: #force_inline proc(sa: ^Scroll_Area) -> f32 {
	return sa.offset + sa.over
}

// Where a wheel notch still gliding will leave it.
scroll_bound :: #force_inline proc(sa: ^Scroll_Area) -> f32 {
	return sa.offset + sa.coast
}

scroll_area_still :: proc(sa: ^Scroll_Area) {
	sa.over, sa.stretch, sa.coast = 0, nil, 0
}

// After a resize or a rebuild.
scroll_area_clamp :: proc(sa: ^Scroll_Area, viewport_h: f32) {
	sa.offset = clamp(sa.offset, 0, max(0, sa.content_h - viewport_h))
}

@(private = "file")
scroll_resist :: proc(pull, view: f32) -> f32 {
	if view <= 0 do return 0
	a := abs(pull)
	return math.sign(pull) * (1 - 1 / (a * SCROLL_PULL / view + 1)) * view
}

// The finger travel that shows as `over`: fingers landing on a bounce take it from where it is.
@(private = "file")
scroll_resist_inverse :: proc(over, view: f32) -> f32 {
	if view <= 0 do return 0
	a := min(abs(over), view * 0.95)
	return math.sign(over) * (1 / (1 - a / view) - 1) * view / SCROLL_PULL
}

@(private = "file")
scroll_let_go :: proc(sa: ^Scroll_Area) {
	sa.stretch = sa.over != 0 ? Scroll_Return{from = sa.over} : nil
}

// One scroll event over the area. `dy` above 0 moves towards the start. Without a phase it moves at
// once and stops at the ends.
scroll_area_wheel :: proc(sa: ^Scroll_Area, dy: f32, viewport_h: f32, phase: i32 = 0) {
	max_s := max(0, sa.content_h - viewport_h)
	ph := Scroll_Phase(phase)
	if ph == .None || g_marks_still || max_s <= 0.5 {
		scroll_area_still(sa)
		sa.offset = clamp(sa.offset - dy, 0, max_s)
		return
	}
	if ph == .Notch {
		sa.over, sa.stretch = 0, nil
		if sa.coast * dy > 0 do sa.coast = 0 // turned round: what was left of the other way is dropped
		sa.coast = clamp(sa.offset + sa.coast - dy, 0, max_s) - sa.offset
		scroll_coast(sa, max_s, SCROLL_NOTCH_FIRST)
		return
	}
	sa.coast = 0
	switch ph {
	case .Began, .Changed:
		pull := f32(0)
		#partial switch s in sa.stretch {
		case Scroll_Held: pull = s.pull
		case Scroll_Return: pull = scroll_resist_inverse(sa.over, viewport_h)
		}
		to := sa.offset + pull - dy
		sa.offset = clamp(to, 0, max_s)
		pull = to - sa.offset
		sa.over = scroll_resist(pull, viewport_h)
		sa.stretch = pull != 0 ? Scroll_Held{pull} : nil
	case .Ended, .Cancelled:
		if _, held := sa.stretch.(Scroll_Held); held do scroll_let_go(sa)
	case .Momentum:
		if _, held := sa.stretch.(Scroll_Held); held do scroll_let_go(sa)
		if sa.stretch != nil do return
		to := sa.offset - dy
		sa.offset = clamp(to, 0, max_s)
		if to != sa.offset do sa.stretch = Scroll_Return{hit = -dy}
	case .None, .Notch:
	}
}

@(private = "file")
scroll_coast :: proc(sa: ^Scroll_Area, max_s, dt: f32) {
	step := abs(sa.coast) < 0.5 ? sa.coast : sa.coast * (1 - math.exp(-dt * SCROLL_NOTCH_RATE))
	to := clamp(sa.offset + step, 0, max_s)
	sa.coast = to == sa.offset + step ? sa.coast - step : 0
	sa.offset = to
}

// Once a frame, before the area is laid out. True while it is moving by itself.
scroll_area_step :: proc(sa: ^Scroll_Area, viewport_h, dt: f32) -> bool {
	if sa.coast != 0 {
		scroll_coast(sa, max(0, sa.content_h - viewport_h), dt)
		return sa.coast != 0
	}
	if _, held := sa.stretch.(Scroll_Held); held && !g_scroll_fingers do scroll_let_go(sa)
	s, back := &sa.stretch.(Scroll_Return)
	if !back do return false
	if s.hit != 0 {
		s.vel = clamp(s.hit / max(dt, 1.0 / 240.0), -SCROLL_FLING_MAX, SCROLL_FLING_MAX)
		s.hit = 0
	}
	s.t += dt
	sa.over = (s.from + SCROLL_FLING_SHARE * s.vel * s.t) * math.exp(-SCROLL_RETURN_RATE * s.t)
	if s.t * SCROLL_RETURN_RATE > 1 && abs(sa.over) < 0.25 { // past a fling's furthest point, and home
		sa.over = 0
		sa.stretch = Scroll_Spent{}
		return false
	}
	return true
}
