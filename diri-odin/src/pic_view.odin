package diri

import "core:math"
import "core:testing"

// Zooming and moving a picture: the full-window view (attachment_zoom.odin) and the Files pane
// (file_view.odin) share it. Pinch, ⌘-scroll, + and − zoom, a scroll or a drag moves, a click goes
// between the whole picture and its real size, 0 goes back.
//
// Zoom is relative to the rect the picture fits in: 1 shows all of it.

PIC_STEP  :: f32(1.5)  // one press of + or −
PIC_TAU   :: f32(0.055) // seconds; clicks and keys glide, a pinch follows the fingers
PIC_CLICK :: f32(4)    // points a press may move and still be a click

Pic_View :: struct {
	zoom, shown:    f32,    // where it is going and where it is drawn; 0 = not set up, reads as 1
	off, shown_off: [2]f32, // the picture's centre from the fitted rect's centre
	vp, fit:        Rect,   // last frame's
	real:           f32,    // zoom at which it has its real size
	pressed, moved: bool,
	down, last:     [2]f32,
}

pic_reset :: proc(v: ^Pic_View) {v^ = {}}

pic_zoom :: proc(v: ^Pic_View) -> f32 {return v.zoom > 0 ? v.zoom : 1}
pic_zoomed :: proc(v: ^Pic_View) -> bool {return pic_zoom(v) > 1.001}

pic_max :: proc(v: ^Pic_View) -> f32 {return max(4, v.real * 8)}

// The zoom a click on the whole picture goes to: its real size, or twice as big when that is
// (nearly) what already shows.
pic_click_zoom :: proc(v: ^Pic_View) -> f32 {return v.real > 1.2 ? v.real : 2}

// Lays the picture out for this frame. `fit`: all of it, inside `vp`; `nat_w`: its real width.
pic_frame :: proc(v: ^Pic_View, vp, fit: Rect, nat_w, dt: f32) -> (r: Rect, anim: bool) {
	if v.zoom <= 0 do v.zoom, v.shown = 1, 1
	v.vp, v.fit = vp, fit
	v.real = nat_w / max(fit.w, 1)
	v.zoom = clamp(v.zoom, 1, pic_max(v))
	pic_clamp(v)
	k := 1 - math.exp(-dt / PIC_TAU)
	v.shown += (v.zoom - v.shown) * k
	v.shown_off += (v.off - v.shown_off) * k
	if abs(v.shown - v.zoom) * max(fit.w, fit.h) < 0.25 && abs(v.shown_off.x - v.off.x) < 0.25 && abs(v.shown_off.y - v.off.y) < 0.25 {
		v.shown, v.shown_off = v.zoom, v.off
	} else {
		anim = true
	}
	w, h := fit.w * v.shown, fit.h * v.shown
	r = Rect{fit.x + fit.w * 0.5 + v.shown_off.x - w * 0.5, fit.y + fit.h * 0.5 + v.shown_off.y - h * 0.5, w, h}
	return
}

// No side comes further in than the view's edge; a side that fits stays centred.
@(private = "file")
pic_clamp :: proc(v: ^Pic_View) {
	c := [2]f32{v.fit.x + v.fit.w * 0.5, v.fit.y + v.fit.h * 0.5}
	axis :: proc(off, centre, size, lo, len: f32) -> f32 {
		if size <= len do return 0
		return clamp(off, lo + len - size * 0.5 - centre, lo + size * 0.5 - centre)
	}
	v.off.x = axis(v.off.x, c.x, v.fit.w * v.zoom, v.vp.x, v.vp.w)
	v.off.y = axis(v.off.y, c.y, v.fit.h * v.zoom, v.vp.y, v.vp.h)
}

// Zooms to `z` with the point under (x, y) staying put. `now`: no glide.
pic_zoom_to :: proc(v: ^Pic_View, z, x, y: f32, now := false) {
	if v.fit.w <= 0 do return
	old := pic_zoom(v)
	v.zoom = clamp(z, 1, pic_max(v))
	c := [2]f32{v.fit.x + v.fit.w * 0.5, v.fit.y + v.fit.h * 0.5}
	p := [2]f32{x, y}
	v.off = p - (p - c - v.off) * (v.zoom / old) - c
	pic_clamp(v)
	if now do v.shown, v.shown_off = v.zoom, v.off
}

pic_zoom_step :: proc(v: ^Pic_View, dir: int) {
	k := dir > 0 ? PIC_STEP : 1 / PIC_STEP
	pic_zoom_to(v, pic_zoom(v) * k, v.vp.x + v.vp.w * 0.5, v.vp.y + v.vp.h * 0.5)
}

pic_toggle :: proc(v: ^Pic_View, x, y: f32) {
	pic_zoom_to(v, pic_zoomed(v) ? 1 : pic_click_zoom(v), x, y)
}

pic_hit :: proc(v: ^Pic_View, x, y: f32) -> bool {
	z := pic_zoom(v)
	w, h := v.fit.w * z, v.fit.h * z
	r := Rect{v.fit.x + v.fit.w * 0.5 + v.off.x - w * 0.5, v.fit.y + v.fit.h * 0.5 + v.off.y - h * 0.5, w, h}
	return v.fit.w > 0 && rect_contains(v.vp, x, y) && rect_contains(r, x, y)
}

// The pointer and the keys. The caller has already checked the event is for the picture; a press
// is only taken on the picture itself.
pic_event :: proc(v: ^Pic_View, ev: Event) -> bool {
	#partial switch ev.kind {
	case .Magnify:
		if i32(ev.key) & CANVAS_MAG_SMART != 0 do pic_toggle(v, ev.x, ev.y)
		else do pic_zoom_to(v, pic_zoom(v) * (1 + clamp(ev.dx, -0.5, 1)), ev.x, ev.y, now = true)
		return true
	case .Scroll:
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 {
			pic_zoom_to(v, pic_zoom(v) * math.exp(clamp(ev.dy, -60, 60) * 0.01), ev.x, ev.y, now = true)
		} else {
			v.off += {ev.dx, ev.dy}
			pic_clamp(v)
			v.shown_off = v.off
		}
		return true
	case .Mouse_Down:
		if !pic_hit(v, ev.x, ev.y) do return false
		v.pressed, v.moved = true, false
		v.down, v.last = {ev.x, ev.y}, {ev.x, ev.y}
		return true
	case .Mouse_Move:
		if !v.pressed do return false
		p := [2]f32{ev.x, ev.y}
		if !v.moved && max(abs(p.x - v.down.x), abs(p.y - v.down.y)) > PIC_CLICK do v.moved = true
		if v.moved {
			v.off += p - v.last
			pic_clamp(v)
			v.shown_off = v.off
			v.last = p
		}
		return true
	case .Mouse_Up:
		if !v.pressed do return false
		v.pressed = false
		if !v.moved do pic_toggle(v, ev.x, ev.y)
		return true
	case .Key_Down:
		#partial switch ev.key {
		case .Equal: pic_zoom_step(v, 1)
		case .Minus: pic_zoom_step(v, -1)
		case .Num_0: pic_zoom_to(v, 1, 0, 0)
		case:        return false
		}
		return true
	}
	return false
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_pic_view_zoom_keeps_the_point_under_the_pointer :: proc(t: ^testing.T) {
	v: Pic_View
	vp := Rect{100, 50, 800, 600}
	fit := Rect{200, 100, 600, 500} // of a picture 1800 wide
	r, _ := pic_frame(&v, vp, fit, 1800, 1.0 / 60)
	testing.expect_value(t, r, fit)
	testing.expect_value(t, v.real, f32(3))

	// Pinch at a point: what was under it still is.
	px, py: f32 = 650, 300
	u, w := (px - r.x) / r.w, (py - r.y) / r.h
	testing.expect(t, pic_event(&v, Event{kind = .Magnify, x = px, y = py, dx = 0.8}))
	r, _ = pic_frame(&v, vp, fit, 1800, 1.0 / 60)
	testing.expectf(t, abs(r.w - 1080) < 0.1, "1.8 times as wide: %v", r.w)
	testing.expectf(t, abs((px - r.x) / r.w - u) < 0.001 && abs((py - r.y) / r.h - w) < 0.001, "the point stays: %v", r)

	// It never leaves a gap at an edge it can cover.
	pic_event(&v, Event{kind = .Scroll, dx = 9000, dy = 9000})
	r, _ = pic_frame(&v, vp, fit, 1800, 1.0 / 60)
	testing.expectf(t, abs(r.x - vp.x) < 0.1 && abs(r.y - vp.y) < 0.1, "stops at the edge: %v", r)

	// 0 goes back to all of it, gliding there.
	pic_event(&v, Event{kind = .Key_Down, key = .Num_0})
	anim := true
	for i := 0; anim && i < 60; i += 1 do r, anim = pic_frame(&v, vp, fit, 1800, 1.0 / 60)
	testing.expect(t, !anim, "it settles")
	testing.expect_value(t, r, fit)

	// A click goes to the real size and back; a drag is not a click.
	click :: proc(v: ^Pic_View, x, y: f32) {
		pic_event(v, Event{kind = .Mouse_Down, x = x, y = y})
		pic_event(v, Event{kind = .Mouse_Up, x = x, y = y})
	}
	click(&v, 500, 300)
	testing.expect_value(t, v.zoom, f32(3))
	pic_event(&v, Event{kind = .Mouse_Down, x = 500, y = 300})
	pic_event(&v, Event{kind = .Mouse_Move, x = 540, y = 300})
	pic_event(&v, Event{kind = .Mouse_Up, x = 540, y = 300})
	testing.expect_value(t, v.zoom, f32(3))
	click(&v, 500, 300)
	testing.expect_value(t, v.zoom, f32(1))
	testing.expect(t, !pic_event(&v, Event{kind = .Mouse_Down, x = 110, y = 60}), "a press beside it isn't its own")
}
