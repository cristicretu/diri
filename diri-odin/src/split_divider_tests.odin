package diri

import "core:testing"

// Where a dragged divider catches, when it lets go, and the one tap each catch is worth.

@(private = "file")
dv_pair :: proc(dir := Split_Dir.Row) -> Split_Tab {
	sp := Split_Tab{active = true, pane_count = 2, node_count = 3}
	sp.nodes[0] = {dir = dir, a = 1, b = 2, ratio = 0.5}
	sp.nodes[1] = {pane = 0}
	sp.nodes[2] = {pane = 1}
	return sp
}

@(private = "file")
Dv :: struct {
	app:   ^App_State,
	sp:    ^Split_Tab,
	x0:    f32, // where the line was picked up
	row:   bool,
}

// Picks up line 0 of a sheet `len` long, with the line at `at`.
@(private = "file")
dv_begin :: proc(sp: ^Split_Tab, len, at: f32) -> (d: Dv) {
	d.app = new(App_State)
	d.app.elapsed_sec = 1
	d.app.active_agent = -1
	d.sp = sp
	d.row = sp.nodes[0].dir == .Row
	sp.nodes[0].ratio = at / len
	vis := &d.app.split_vis
	vis.sheet = d.row ? Rect{0, 0, len, 700} : Rect{0, 0, 1000, len}
	vis.hov[0], vis.hov_n = true, 1
	d.x0 = at
	split_grab_begin(d.app, sp, d.row ? at : 300, d.row ? 300 : at)
	haptic_test_begin()
	return
}

@(private = "file")
dv_end :: proc(d: ^Dv) {
	haptic_test_end()
	free(d.app)
}

// The pointer to `x`; where the line is then.
@(private = "file")
dv_to :: proc(d: ^Dv, x: f32, fine := false) -> f32 {
	g_haptic_frame += 1
	split_grab_move(d.app, d.sp, d.row ? x : 300, d.row ? 300 : x, fine)
	t := sx_from(d.sp)
	lay := sx_solve(&t, d.app.split_vis.sheet.w, d.app.split_vis.sheet.h)
	return lay.seams[0].pos
}

@(test)
test_split_divider_half_catches_once :: proc(t: ^testing.T) {
	sp := dv_pair()
	d := dv_begin(&sp, 1200, 500)
	defer dv_end(&d)

	testing.expect_value(t, dv_to(&d, 594), f32(594)) // the edge of its reach is outside it
	testing.expect_value(t, len(g_haptic_taps), 0)
	testing.expect_value(t, dv_to(&d, 595), f32(600))
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, g_haptic_taps[0], Haptic_Tap{.Alignment, 2}) // the frame it catches

	// A finger resting on the edge: the line stays and the trackpad is quiet.
	for k in 0 ..< 200 do testing.expect_value(t, dv_to(&d, k % 2 == 0 ? 592 : 596), f32(600))
	for x := f32(592); x < 609; x += 1 do testing.expect_value(t, dv_to(&d, x), f32(600))
	testing.expect_value(t, len(g_haptic_taps), 1)

	// Letting go is silent and puts the line back under the pointer.
	testing.expect_value(t, dv_to(&d, 609), f32(609))
	testing.expect_value(t, dv_to(&d, 607), f32(607)) // not back until it is within reach again
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, dv_to(&d, 605), f32(600))
	testing.expect_value(t, len(g_haptic_taps), 2)
}

@(test)
test_split_divider_thirds_are_lighter :: proc(t: ^testing.T) {
	sp := dv_pair()
	d := dv_begin(&sp, 1200, 500)
	defer dv_end(&d)
	testing.expect_value(t, dv_to(&d, 405), f32(405)) // a half would have caught here
	testing.expect_value(t, dv_to(&d, 403), f32(400))
	testing.expect_value(t, dv_to(&d, 394), f32(400))
	testing.expect_value(t, dv_to(&d, 393), f32(393))
	testing.expect_value(t, len(g_haptic_taps), 1)

	// All the way across: a third, a half, a third, and nothing in between.
	for x := f32(380); x <= 860; x += 1 do _ = dv_to(&d, x)
	testing.expect_value(t, len(g_haptic_taps), 4)
	// A fast pass that never comes near one isn't slowed or tapped.
	testing.expect_value(t, dv_to(&d, 620), f32(620))
	testing.expect_value(t, dv_to(&d, 480), f32(480))
	testing.expect_value(t, len(g_haptic_taps), 4)
}

@(test)
test_split_divider_stacked :: proc(t: ^testing.T) {
	sp := dv_pair(.Column)
	d := dv_begin(&sp, 900, 380)
	defer dv_end(&d)
	testing.expect_value(t, dv_to(&d, 446), f32(450))
	testing.expect_value(t, dv_to(&d, 303), f32(300))
	testing.expect_value(t, len(g_haptic_taps), 2)
}

@(test)
test_split_divider_picked_up_at_a_stop :: proc(t: ^testing.T) {
	sp := dv_pair()
	d := dv_begin(&sp, 1200, 600)
	defer dv_end(&d)
	// It is there already: pressing and trembling is no catch.
	for x in ([]f32{601, 599, 604, 600}) do testing.expect_value(t, dv_to(&d, x), f32(600))
	testing.expect_value(t, len(g_haptic_taps), 0)
	testing.expect_value(t, dv_to(&d, 640), f32(640))
	testing.expect_value(t, dv_to(&d, 602), f32(600))
	testing.expect_value(t, len(g_haptic_taps), 1)
}

@(test)
test_split_divider_option_passes_freely :: proc(t: ^testing.T) {
	sp := dv_pair()
	d := dv_begin(&sp, 1200, 500)
	defer dv_end(&d)
	for x := f32(500); x <= 700; x += 1 do testing.expect_value(t, dv_to(&d, x, true), x)
	testing.expect_value(t, len(g_haptic_taps), 0)

	// Placed with ⌥ just beside a half, ⌥ let go first: it stays where it was put.
	testing.expect_value(t, dv_to(&d, 603, true), f32(603))
	testing.expect_value(t, dv_to(&d, 602), f32(602))
	testing.expect_value(t, len(g_haptic_taps), 0)
	_ = dv_to(&d, 640)
	testing.expect_value(t, dv_to(&d, 602), f32(600)) // coming to it anew
	testing.expect_value(t, len(g_haptic_taps), 1)
	testing.expect_value(t, dv_to(&d, 602, true), f32(602)) // ⌥ takes it off again
	testing.expect_value(t, len(g_haptic_taps), 1)
}

// A third narrower than a pane can be is no stop: the line rests at the least width and there is nothing to feel.
@(test)
test_split_divider_least_size :: proc(t: ^testing.T) {
	sp := dv_pair()
	d := dv_begin(&sp, 560, 260)
	defer dv_end(&d)
	for x := f32(260); x > SPLIT_PANE_MIN_W * 0.6; x -= 1 {
		testing.expect_value(t, dv_to(&d, x), max(x, SPLIT_PANE_MIN_W))
	}
	testing.expect_value(t, len(g_haptic_taps), 0)
	testing.expect_value(t, dv_to(&d, 277), f32(280)) // the half is still there
	testing.expect_value(t, len(g_haptic_taps), 1)
	_ = dv_to(&d, 60)
	testing.expect(t, sp.nodes[1].fold, "pushed well past, it folds to its title")
	testing.expect_value(t, len(g_haptic_taps), 1)
}

// Wherever the pointer goes, a tap means the line is at a stop now and wasn't being held there before.
@(test)
test_split_divider_tap_is_a_catch :: proc(t: ^testing.T) {
	for w in ([]f32{380, 430, 560, 640, 700, 1200, 1800}) {
		sp := dv_pair()
		d := dv_begin(&sp, w, w * 0.45)
		seed := u32(w)
		x, taps := w * 0.45, 0
		for _ in 0 ..< 4000 {
			seed = seed * 1664525 + 1013904223
			x = clamp(x + f32(i32(seed >> 16) % 9 - 4), 1, w - 1)
			was := d.app.split_vis.grab.stop[0]
			pos := dv_to(&d, x)
			if len(g_haptic_taps) == taps do continue
			testing.expectf(t, len(g_haptic_taps) == taps + 1, "%v: one", w)
			taps += 1
			at_stop := false
			for f in ([]f32{0.5, 1.0 / 3, 2.0 / 3}) do at_stop ||= abs(pos - w * f) <= 1
			testing.expectf(t, at_stop && !was.held, "%v: at %v", w, pos)
		}
		dv_end(&d)
	}
}
