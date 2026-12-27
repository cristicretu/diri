package diri

import "core:math"

// ── The mark at the right end of a sidebar row ───────────────────────────────
// Working is nine dots (mark_patterns.odin). When the agent stops, the dots come together and what they
// leave says why: one dot, it finished; a speech bubble, it asks you something; a red circle with an
// exclamation mark, it failed. So the three differ in shape, not only in colour, and the change is seen
// as one thing turning into another.
//
// Cost: half a second of frames once per change seen on screen, then nothing. Reduce Motion: the new mark
// is simply there.

ROW_MARK_GATHER_S :: f32(0.26) // the nine dots reach the middle
ROW_MARK_SWELL_AT :: f32(0.22) // the new mark starts just before they do
ROW_MARK_SWELL_S  :: f32(0.30)
ROW_MARK_S        :: ROW_MARK_SWELL_AT + ROW_MARK_SWELL_S

Row_Mark_Mem :: struct {
	key:     u64,
	working: bool,
	at:      f64, // when it stopped while we watched, on the state edges' clock; -1 = never
}

g_row_marks: [MAX_AGENTS]Row_Mark_Mem // by agent index, checked by key

// Once a frame, from state_edge_track: what stopped working since the last one.
row_mark_note :: proc(i: int, key: u64, status: Thread_Status, now: f64) {
	m := &g_row_marks[i]
	working := thread_status_animates(status)
	if m.key != key {
		m^ = {key = key, working = working, at = -1}
		return
	}
	if m.working && !working do m.at = status == .Idle ? -1 : now
	if working do m.at = -1
	m.working = working
}

@(private = "file")
mark_out :: proc(x: f32) -> f32 {
	q := 1 - clamp(x, 0, 1)
	return 1 - q * q * q
}

// Draws the mark of row `idx` centred on (cx, cy). True while the dots are turning into it.
row_mark_draw :: proc(dl: ^Draw_List, idx: int, kind: Sbg_Slot_Kind, status: Thread_Status, cx, cy: f32, th: ^Theme, elapsed: f64, emph: bool, ink: ^Row_Ink = nil) -> bool {
	if kind == .Working || kind == .Setting_Up do return draw_status_indicator(dl, status, cx, cy, th, elapsed, emph, ink = ink)
	age := ROW_MARK_S
	if idx >= 0 && idx < MAX_AGENTS && !g_marks_still && g_row_marks[idx].at >= 0 {
		age = f32(max(g_edge.t - g_row_marks[idx].at, 0))
	}
	if kind == .Left_On {
		// The nine dots stay where they are and go quiet, all but the middle one.
		c := row_ink(ink, emph ? th.text : th.text_secondary)
		if age >= ROW_MARK_S do return draw_status_indicator(dl, .Left_On, cx, cy, th, elapsed, emph, ink = ink)
		u := mark_out(age / ROW_MARK_S)
		draw_left_on_mark(dl, cx, cy, c, 1 - u)
		return true
	}
	if age >= ROW_MARK_S {
		row_mark_shape(dl, kind, cx, cy, 1, 1, th, ink)
		return false
	}
	if age < ROW_MARK_GATHER_S {
		p := age / ROW_MARK_GATHER_S
		k := 1 - p * p * (3 - 2 * p)
		g := mark_geom(cx, cy, MARK_DOT, MARK_GAP, 0)
		c := row_ink(ink, emph ? th.text : th.text_secondary)
		c[3] *= 0.8 * (1 - clamp((p - 0.8) / 0.2, 0, 1))
		for i in 0 ..< 9 {
			x := (f32(i % 3) - 1) * (g.dot + g.gap) * k
			y := (f32(i / 3) - 1) * (g.dot + g.gap) * k
			draw_rect(dl, Rect{cx + x - g.dot * 0.5, cy + y - g.dot * 0.5, g.dot, g.dot}, c, g.dot * MARK_ROUND)
		}
	}
	if u := (age - ROW_MARK_SWELL_AT) / ROW_MARK_SWELL_S; u > 0 do row_mark_shape(dl, kind, cx, cy, 0.3 + 0.7 * mark_out(u), clamp(u * 4, 0, 1), th, ink)
	return true
}

// The still mark, `s` of its size.
row_mark_shape :: proc(dl: ^Draw_List, kind: Sbg_Slot_Kind, cx, cy, s, a: f32, th: ^Theme, on: ^Row_Ink = nil) {
	c := row_ink(on, sbg_slot_color(kind, th))
	full := c
	c[3] *= a
	box :: proc(dl: ^Draw_List, cx, cy, x, y, w, h, s, rad: f32, c: Color) { // around the centre, scaled with it
		draw_rect(dl, Rect{cx + x * s, cy + y * s, w * s, h * s}, c, rad * s)
	}
	#partial switch kind {
	case .Approval, .Input:
		// A bubble with its tail at the lower left. The tail is a few narrowing strips: at this size they
		// read as one slanted edge, and the app has no triangle.
		box(dl, cx, cy, -7, -6, 14, 10, s, 3.4, c)
		for i in 0 ..< 6 do box(dl, cx, cy, -4, 3.5 + f32(i) * 0.5, 3.2 - f32(i) * 0.5, 0.5, s, 0, c)
	case .Failed:
		box(dl, cx, cy, -6.5, -6.5, 13, 13, s, 6.5, c)
		if on != nil && on.one && full != sbg_failed_color(th) { // red does not read here: a red badge in a ring of ink that does
			full = rgba_hex(0xDC2626)
			red := full
			red[3] = a
			box(dl, cx, cy, -5.1, -5.1, 10.2, 10.2, s, 5.1, red)
		}
		ink := row_ink_inside(on, full, on != nil && on.one ? Color{1, 1, 1, 1} : surface_color(th, 0))
		ink[3] = a
		box(dl, cx, cy, -0.8, -3.6, 1.6, 4.6, s, 0.8, ink)
		box(dl, cx, cy, -0.9, 2.0, 1.8, 1.8, s, 0.9, ink)
	case .Woke:
		draw_ui_icon(dl, .Alarm_Clock, cx, cy, math.round(11 * s), c)
	case .Done:
		box(dl, cx, cy, -3.5, -3.5, 7, 7, s, 3.5, c)
	}
}
