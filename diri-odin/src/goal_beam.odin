package diri

import "core:math"
import "core:testing"

// The beam that rides the composer while its message starts with "/goal": the composer gets
// border-beam's "md" beam, the "/goal" word an "sm" beam of its own.
//
// Ported from border-beam 1.6.0 (https://github.com/Jakubantalik/Libraries.dev): the rotate family's
// "colorful" palettes, conic window, highlight, inner glow, bloom and hue drift (beam-spec.json,
// BorderBeamKit's RotateBeamLayers and beamRotateLayer). The layer maths is in shader.metal and
// plat/quad.shader (kind 13); this file keeps its clock and fades and emits one quad per layer.
// MIT License. Copyright (c) 2026 Jakub Antalik. Full text: docs/third-party/border-beam.txt
//
// Cost: nothing while no draft starts with "/goal". While one does, the window redraws at the
// display's rate only while it is key and something was typed or clicked in the last
// GOAL_BEAM_SPIN_SEC; after that the beam holds still where it is and the app makes no wakeups
// for it. Reduce Motion holds it still from the start; its fades stay.

GOAL_BEAM_WORD      :: "/goal"
GOAL_BEAM_TURN_SEC  :: 1.96 // defaults.duration.rotate
GOAL_BEAM_FADE_IN   :: 0.6
GOAL_BEAM_FADE_OUT  :: 0.5
GOAL_BEAM_HUE_SEC   :: 12.0 // defaults.rotateHueShiftPeriod
GOAL_BEAM_HUE_RANGE :: 30.0 // defaults.hueRange, degrees either way
GOAL_BEAM_SPIN_SEC  :: CARET_BLINK_STOP_SEC // spins as long as a caret would blink
GOAL_BEAM_BRIGHT    :: f32(1.3) // defaults.brightnessFallback
GOAL_BEAM_BLOOM_BLUR :: f32(8.0) // rotate.bloomBlurPx
GOAL_BEAM_STILL_TURN :: 0.18 // where Reduce Motion holds it: the window over the top-right corner

Goal_Beam_Size :: enum u8 {
	Md, // the composer
	Sm, // the "/goal" word
}

Goal_Beam :: struct {
	clock:      f64, // beam time: moves only while the beam spins
	last_frame: f64, // g_app.elapsed_sec of the last frame the composer was drawn in
	shown:      bool, // the draft starts with "/goal"
	fade_from:  f32,
	fade_start: f64, // on the beam's own frame clock (last_frame)
	fade:       f32, // eased 0..1
	wants_frame: bool,
}

g_goal_beam: Goal_Beam

// Whether `text` asks for a goal: "/goal" alone or followed by a space or newline.
goal_beam_starts_goal :: proc(text: string) -> bool {
	n := len(GOAL_BEAM_WORD)
	if len(text) < n || text[:n] != GOAL_BEAM_WORD do return false
	return len(text) == n || text[n] == ' ' || text[n] == '\n' || text[n] == '\t'
}

// CSS `ease`, cubic-bezier(0.25, 0.1, 0.25, 1): the library's fade curve.
goal_beam_ease :: proc(x: f32) -> f32 {
	if x <= 0 do return 0
	if x >= 1 do return 1
	lo, hi, t: f32 = 0, 1, x
	for _ in 0 ..< 12 {
		mt := 1 - t
		bx := 3 * mt * mt * t * 0.25 + 3 * mt * t * t * 0.25 + t * t * t
		if bx < x do lo = t; else do hi = t
		t = (lo + hi) * 0.5
	}
	mt := 1 - t
	return 3 * mt * mt * t * 0.1 + 3 * mt * t * t * 1.0 + t * t * t
}

// Once per frame the composer is drawn in. `since_input` = seconds since the last key or click,
// `still` = Reduce Motion. Returns whether the beam wants another frame.
goal_beam_step :: proc(gb: ^Goal_Beam, shown: bool, now: f64, since_input: f64, window_key, still: bool) -> bool {
	dt := gb.last_frame > 0 ? clamp(now - gb.last_frame, 0, 0.05) : 0
	gb.last_frame = now
	if shown != gb.shown {
		gb.fade_from = gb.fade
		gb.fade_start = now
		gb.shown = shown
	}
	dur := f64(shown ? GOAL_BEAM_FADE_IN : GOAL_BEAM_FADE_OUT)
	p := f32(clamp((now - gb.fade_start) / dur, 0, 1))
	target: f32 = shown ? 1 : 0
	gb.fade = gb.fade_from + (target - gb.fade_from) * goal_beam_ease(p)
	fading := p < 1 && gb.fade_from != target // a fresh app is at rest, not mid-fade

	spinning := shown && !still && window_key && since_input < GOAL_BEAM_SPIN_SEC
	if spinning do gb.clock += dt
	if !shown && !fading do gb.clock = 0 // the next goal starts from the top again
	gb.wants_frame = spinning || fading
	return gb.wants_frame
}

// The beam's turn (0..1 of a full turn, clockwise from 12 o'clock) and hue drift in degrees.
goal_beam_turn_hue :: proc(clock: f64, still: bool) -> (turn, hue: f32) {
	if still do return GOAL_BEAM_STILL_TURN, 0
	turn = f32(math.mod(clock / GOAL_BEAM_TURN_SEC, 1.0))
	ping := (1 - math.cos(2 * math.PI * clock / GOAL_BEAM_HUE_SEC)) * 0.5
	hue = f32(-GOAL_BEAM_HUE_RANGE + 2 * GOAL_BEAM_HUE_RANGE * ping)
	return
}

// Per size and theme: sizeThemePresets in beam-spec.json.
Goal_Beam_Look :: struct {
	stroke, inner, bloom: f32, // layer opacities
	shadow_a:             f32, // inset shadow: white on dark, black on light
	shadow_blur:          f32,
	saturation:           f32,
	edge_px:              f32, // inner glow fades this far in from each edge (md only)
}

goal_beam_look :: proc(size: Goal_Beam_Size, dark: bool) -> Goal_Beam_Look {
	switch size {
	case .Md:
		return dark ? {0.26, 0.42, 0.24, 0.27, 9, 1.2, 28} : {0.12, 0.26, 0.34, 0.14, 9, 1.5, 28}
	case .Sm:
		return dark ? {0.46, 0.24, 0.38, 0.30, 5, 1.2, 0} : {0.12, 0.30, 0.16, 0.14, 5, 1.8, 0}
	}
	return {}
}

// Inner glow, stroke, bloom: the library's z-order. `alpha` scales the whole beam.
goal_beam_draw_at :: proc(dl: ^Draw_List, r: Rect, radius: f32, size: Goal_Beam_Size, dark: bool, turn, hue, alpha: f32) {
	if alpha <= 0.002 || r.w <= 2 || r.h <= 2 do return
	lk := goal_beam_look(size, dark)
	layers := [3]struct { opacity, blur: f32 }{
		{lk.inner, lk.shadow_blur},
		{lk.stroke, 0},
		{lk.bloom, GOAL_BEAM_BLOOM_BLUR},
	}
	layer_ids := [3]f32{1, 0, 2}
	for l, i in layers {
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = layer_ids[i], g = dark ? 1 : 0, b = size == .Sm ? 1 : 0, a = min(1, l.opacity) * alpha,
			border_r = GOAL_BEAM_BRIGHT, border_g = lk.saturation, border_b = lk.shadow_a, border_a = lk.edge_px,
			corner_radius = radius,
			border_width = 1,
			shadow_blur = l.blur,
			kind = 13,
			u0 = turn, u1 = turn, v0 = hue, v1 = hue,
		})
	}
}

// The beam in its current state, over `r`.
goal_beam_draw :: proc(dl: ^Draw_List, r: Rect, radius: f32, size: Goal_Beam_Size, th: ^Theme) {
	gb := &g_goal_beam
	if gb.fade <= 0.002 do return
	turn, hue := goal_beam_turn_hue(gb.clock, g_marks_still)
	goal_beam_draw_at(dl, r, radius, size, th.dark, turn, hue, gb.fade)
}

// Called by the composer each frame it is drawn.
goal_beam_frame :: proc(field: ^Text_Field) {
	shown := field.marked_len == 0 && goal_beam_starts_goal(field_str(field))
	goal_beam_step(&g_goal_beam, shown, f64(g_app.elapsed_sec), g_caret.now - g_caret.reset_at, g_caret.window_key, g_marks_still)
}

// Read once per frame by app_frame: true while the beam spins or fades. Clears the request, so a
// frame without a composer (another page) stops asking.
goal_beam_take_anim :: proc() -> bool {
	w := g_goal_beam.wants_frame
	g_goal_beam.wants_frame = false
	return w
}

GOAL_WORD_PAD_X :: f32(7.0)

// The pill behind the "/goal" word: x = where the word starts, w = its width. Text is drawn over
// it by the caller, where it would be anyway; the pill's padding and bloom reach into the margin.
draw_goal_word_beam :: proc(dl: ^Draw_List, x, w: f32, line_box: Rect, pt: f32, th: ^Theme) {
	gb := &g_goal_beam
	h := min(line_box.h - 2.0, pt + 6.0)
	cy := line_box.y + line_box.h * 0.5 + pt * 0.03 // the optical centre draw_text_centered_y uses
	pr := Rect{x - GOAL_WORD_PAD_X, cy - h * 0.5, w + GOAL_WORD_PAD_X * 2.0, h}
	old := dl.clip
	if old.w > 0 do dl.clip = Rect{old.x - GOAL_WORD_PAD_X - 12.0, old.y - 12.0, old.w + GOAL_WORD_PAD_X + 24.0, old.h + 24.0}
	defer dl.clip = old
	fill := th.hover_fill
	fill[3] *= gb.fade
	draw_rect(dl, pr, fill, h * 0.5)
	goal_beam_draw(dl, pr, h * 0.5, .Sm, th)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_goal_beam_starts_goal :: proc(t: ^testing.T) {
	testing.expect(t, goal_beam_starts_goal("/goal"))
	testing.expect(t, goal_beam_starts_goal("/goal ship the importer"))
	testing.expect(t, goal_beam_starts_goal("/goal\nfirst line"))
	testing.expect(t, !goal_beam_starts_goal("/goals"))
	testing.expect(t, !goal_beam_starts_goal("/go"))
	testing.expect(t, !goal_beam_starts_goal(" /goal"))
	testing.expect(t, !goal_beam_starts_goal("set a /goal"))
	testing.expect(t, !goal_beam_starts_goal(""))
}

@(test)
test_goal_beam_fades_spins_and_settles :: proc(t: ^testing.T) {
	gb: Goal_Beam
	now := 1.0
	testing.expect(t, !goal_beam_step(&gb, false, 0.01, 0, true, false), "fresh app, clock near 0: no frames")
	testing.expect(t, !goal_beam_step(&gb, false, now, 0, true, false), "no goal: no frames")

	// Typing "/goal": fades in over 0.6 s and spins.
	for i in 0 ..< 40 {
		now += 1.0 / 60.0
		testing.expect(t, goal_beam_step(&gb, true, now, 0.1, true, false))
	}
	testing.expect(t, gb.fade > 0.99, "faded in after 0.66 s")
	testing.expect(t, gb.clock > 0.6, "the beam moved")

	// Nothing typed for longer than a caret blinks: the beam holds still and asks for nothing.
	held := gb.clock
	now += 1.0 / 60.0
	testing.expect(t, !goal_beam_step(&gb, true, now, GOAL_BEAM_SPIN_SEC + 1, true, false))
	testing.expect_value(t, gb.clock, held)

	// Window not key: also still.
	now += 1.0 / 60.0
	testing.expect(t, !goal_beam_step(&gb, true, now, 0.1, false, false))

	// Sent (draft cleared): fades out over 0.5 s, then stops and rewinds.
	frames := 0
	for goal_beam_step(&gb, false, now, 0.1, true, false) {
		now += 1.0 / 60.0
		frames += 1
		if frames > 100 do break
	}
	testing.expect(t, frames >= 28 && frames <= 32, "a 0.5 s fade-out")
	testing.expect_value(t, gb.fade, f32(0))
	testing.expect_value(t, gb.clock, 0.0)
}

@(test)
test_goal_beam_reduce_motion_holds_still :: proc(t: ^testing.T) {
	gb: Goal_Beam
	now := 1.0
	for _ in 0 ..< 60 {
		now += 1.0 / 60.0
		goal_beam_step(&gb, true, now, 0.1, true, true)
	}
	testing.expect(t, gb.fade > 0.99, "fades still play")
	testing.expect_value(t, gb.clock, 0.0)
	testing.expect(t, !goal_beam_step(&gb, true, now + 0.016, 0.1, true, true), "faded in and still: no frames")
	turn, hue := goal_beam_turn_hue(gb.clock, true)
	testing.expect_value(t, turn, f32(GOAL_BEAM_STILL_TURN))
	testing.expect_value(t, hue, f32(0))
}

@(test)
test_goal_beam_turn_and_hue :: proc(t: ^testing.T) {
	turn, hue := goal_beam_turn_hue(0, false)
	testing.expect_value(t, turn, f32(0))
	testing.expect_value(t, hue, f32(-GOAL_BEAM_HUE_RANGE))
	turn, hue = goal_beam_turn_hue(GOAL_BEAM_TURN_SEC * 0.5, false)
	testing.expect(t, abs(turn - 0.5) < 1e-4)
	_, hue = goal_beam_turn_hue(GOAL_BEAM_HUE_SEC * 0.5, false)
	testing.expect(t, abs(hue - GOAL_BEAM_HUE_RANGE) < 1e-3)
}

@(test)
test_goal_beam_emits_three_layers :: proc(t: ^testing.T) {
	quads: [8]Quad
	dl := Draw_List{quads = raw_data(quads[:]), cap = len(quads)}
	goal_beam_draw_at(&dl, Rect{10, 10, 600, 120}, 22, .Md, true, 0.25, 0, 1)
	testing.expect_value(t, dl.count, i32(3))
	for q in quads[:3] do testing.expect_value(t, q.kind, f32(13))
	testing.expect_value(t, quads[0].r, f32(1)) // inner glow first
	testing.expect_value(t, quads[1].r, f32(0)) // then the stroke
	testing.expect_value(t, quads[2].r, f32(2)) // bloom on top
	dl.count = 0
	goal_beam_draw_at(&dl, Rect{10, 10, 600, 120}, 22, .Md, true, 0.25, 0, 0)
	testing.expect_value(t, dl.count, i32(0))
}
