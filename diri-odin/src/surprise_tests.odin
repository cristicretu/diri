package diri

import "core:math"
import "core:slice"
import "core:testing"

@(private = "file")
sur_test_reset :: proc(held := false) {
	sur_world_clear()
	delete(g_sur.draws)
	delete(g_sur.inst)
	g_sur = {seed = 12345, held = held}
}

@(test)
test_surprises_take_turns :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	last: Sur_Kind
	seen: u16
	for round in 0 ..< 40 {
		been: bit_set[Sur_Kind]
		for i in 0 ..< len(Sur_Kind) {
			k: Sur_Kind
			k, seen = sur_pick(seen, last, sur_rand())
			testing.expect(t, k not_in been, "none comes twice before all ten have been")
			if i == 0 && round > 0 do testing.expect(t, k != last, "nor the last one first in the next round")
			been += {k}
			seen |= u16(1) << u8(k)
			last = k
		}
	}
	k, left := sur_pick(0xffff, .Flood, 0.999) // a damaged file: bits that stand for none
	testing.expect(t, k != .Flood && left == 0)
}

@(test)
test_surprises_are_rare :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	for first in ([]bool{true, false}) { // since the app started, the very first chat may have one
		lo, hi := max(int), 0
		for _ in 0 ..< 500 {
			g_sur.rolled = !first
			sur_roll()
			lo, hi = min(lo, g_sur.wait), max(hi, g_sur.wait)
		}
		testing.expect_value(t, lo, first ? 0 : SUR_GAP_MIN)
		testing.expect_value(t, hi, SUR_GAP_MAX)
	}
	{
		still := g_marks_still
		defer g_marks_still = still
		g_marks_still = false
		held := g_xm
		defer g_xm = held
		g_xm = {held = true} // not the snow week
		g_sur.wait = 2
		for want in ([]int{1, 0, 0}) {
			testing.expect(t, !sur_begin("t", true, 1, {0, 0, 100, 40}, {0, 0, 800, 600}), "nothing without its programs")
			testing.expect_value(t, g_sur.wait, want)
		}
		g_sur.wait = 2
		g_marks_still = true
		_ = sur_begin("t", true, 1, {0, 0, 100, 40}, {0, 0, 800, 600})
		testing.expect_value(t, g_sur.wait, 2) // Reduce Motion: no send counts
	}
}

@(test)
test_surprises_only_for_short_plain_messages :: proc(t: ^testing.T) {
	view := Rect{0, 50, 800, 500}
	br := Rect{500, 200, 200, 40}
	testing.expect(t, sur_fits(true, 1, br, view))
	testing.expect(t, sur_fits(true, 3, br, view))
	testing.expect(t, !sur_fits(true, 4, br, view), "four lines")
	testing.expect(t, !sur_fits(false, 1, br, view), "a picture, a quote, a waiting message")
	testing.expect(t, !sur_fits(true, 1, {500, 10, 200, 40}, view), "above the chat")
	testing.expect(t, !sur_fits(true, 1, {500, 700, 200, 40}, view), "below it")
}

// Every one of them begins and ends with the composer and the message exactly where they stand, so the
// frame before and the frame after are the same picture; and all it hands the GPU is a number.
@(test)
test_surprises_begin_and_end_in_place :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	for k in Sur_Kind do for fps in ([]f32{120, 60, 24}) do for wide in ([]bool{true, false}) {
		sur_world_clear()
		g_sur.fly = 0
		g_sur.on, g_sur.kind, g_sur.t, g_sur.clock = true, k, -SUR_FALL, 30
		g_sur.noted = true
		c := &g_sur.frame.common
		c.sheet = wide ? {244, 8, 1028, 784} : {252, 8, 500, 544}
		c.box = wide ? {440, 690, 640, 50} : {284, 450, 436, 50}
		c.top = 60
		g_sur.note = wide ? {860, 160, 220, 40} : {520, 380, 200, 40}
		c.mail = {g_sur.note.x, g_sur.note.y, g_sur.note.w, g_sur.note.h}
		g_sur.home = {c.box.x + 30, c.box.y - 300, c.box.z - 60, 52} // where it was written
		g_sur.from = {c.box.x + 120, c.box.y + 25}
		g_sur.start = {g_sur.home.x + 120, g_sur.home.y + 26}
		quads: [12]Quad
		for &q, i in quads do q = {kind = 1, x = g_sur.note.x + 14 + f32(i) * 12, y = g_sur.note.y + 12, w = 9, h = 14}
		if k == .Seeds do sur_cut_words(quads[:], g_sur.note, g_sur.note.x + 14, g_sur.note.y + 10, 20)
		for frame := 0; g_sur.t + SUR_FALL < sur_dur(); frame += 1 {
			g_sur.rise = clamp(g_sur.t / SUR_TIMES[k].lead, 0, 1)
			clear(&g_sur.draws)
			clear(&g_sur.inst)
			sur_step(1 / fps)
			if frame == 0 {
				d := c.drop
				testing.expect(t, abs(c.box.x + c.box.z * 0.5 + d.x - g_sur.home.x - g_sur.home.w * 0.5) < 0.01 && abs(c.box.y + c.box.w * 0.5 + d.y - g_sur.home.y - g_sur.home.h * 0.5) < 0.01, "it begins where the home had it")
				testing.expect(t, abs(c.box.z * (1 + d.z) - g_sur.home.w) < 0.01 && abs(c.box.w * (1 + d.w) - g_sur.home.h) < 0.01, "and as large")
			}
			if g_sur.t + SUR_FALL >= SUR_LAND do testing.expect(t, c.drop == {}, "down by then")
			testing.expect(t, len(g_sur.draws) > 0)
			for x in g_sur.inst do if math.is_nan(x) || math.is_inf(x) {
				testing.fail_now(t, "not a number")
			}
			last := g_sur.t + SUR_FALL + 1 / fps >= sur_dur()
			boxes, notes := 0, 0
			for d in g_sur.draws {
				testing.expect(t, d.first % 4 == 0 && int(d.first) <= len(g_sur.inst) && d.count > 0)
				for row in d.k do for x in row do if math.is_nan(x) || math.is_inf(x) do testing.fail_now(t, "not a number")
				if d.prog == .Low do continue
				used := false
				for p in SUR_PROGS[k] do used |= p == d.prog
				testing.expectf(t, used, "%v draws %v, which isn't made for it", k, d.prog)
				#partial switch d.prog {
				case .Foil_Skin: // the balloon's own: where it is on the page, and how full
					if d.k[1][2] < 0.5 do continue
					notes += 1
					if last {
						off := math.hypot(d.k[0][0] - g_sur.note.x - g_sur.note.w * 0.5, d.k[0][1] - g_sur.note.y - g_sur.note.h * 0.5)
						testing.expectf(t, off < 0.6 && abs(d.k[0][2]) < 0.002 && abs(d.k[1][0]) < 0.01, "%v, %v fps: %v off, %v turned, %v full", k, fps, off, d.k[0][2], d.k[1][0])
					}
				case .Card, .Flood_Card, .Falls_Card, .Lamp_Box, .Leaf_Note:
					note := d.k[1][3] > 0.5
					if note do notes += 1
					else do boxes += 1
					if last || !note && frame == 0 {
						off := math.hypot(d.k[0][0], d.k[0][1])
						testing.expectf(t, off < 0.6 && abs(d.k[0][3] - 1) < 0.01 && abs(d.k[1][2]) < 0.002, "%v, %v fps, frame %v, note %v: %v off, %v turned", k, fps, frame, note, off, d.k[1][2])
					}
				}
			}
			if last do testing.expectf(t, boxes > 0 && notes == 1, "%v ends with the composer and the message drawn", k)
			g_sur.t += 1 / fps
			g_sur.fly += 1 / fps
			g_sur.clock += 1 / fps
		}
	}
	sur_end()
	testing.expect(t, !g_sur.on && g_sur.draws == nil && g_sur.inst == nil && g_sur.leaves == nil && g_sur.fluff == nil && g_sur.bits == nil, "nothing is held afterwards")
}

// The words cut up for the seeds: every letter in one piece, none in two.
@(test)
test_surprise_words_cut_whole :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	quads: [150]Quad
	for &q, i in quads do q = {kind = 1, x = 100 + f32(i % 50) * 8, y = 200 + f32(i / 50) * 20 + 4, w = 7, h = 12}
	sur_cut_words(quads[:], {90, 190, 420, 80}, 100, 200, 20)
	testing.expect(t, len(g_sur.pieces) <= 48 && len(g_sur.pieces) > 30)
	for q in quads {
		n := 0
		for p in g_sur.pieces {
			x, y := q.x + q.w * 0.5 - 90, q.y + q.h * 0.5 - 190
			if x >= p.x && x < p.x + p.w && y >= p.y && y < p.y + p.h do n += 1
		}
		testing.expect_value(t, n, 1)
	}
}

@(test)
test_surprises_stop_where_they_are_slow :: proc(t: ^testing.T) {
	run :: proc(secs: []f64, rounds: int) -> bool {
		p: Sur_Pace
		for _ in 0 ..< rounds do for s in secs do if sur_too_slow(&p, s) do return true
		return false
	}
	testing.expect(t, !run({1.0 / 120}, 200))
	testing.expect(t, !run({1.0 / 30}, 200), "a 30 Hz screen keeps up")
	testing.expect(t, !run({1.0 / 60, 1.0 / 60, 0.08}, 200), "a hitch now and then")
	testing.expect(t, !run({0.2}, 200), "a covered window draws five a second")
	testing.expect(t, run({0.06}, SUR_JUDGE), "16 a second")
	testing.expect(t, !run({0.06}, SUR_JUDGE - 1))
}

// On the home: the composer is drawn, no message is, and with no time going by it is the same picture, so
// it can stand still without a frame.
@(test)
test_surprises_on_the_home :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	for k in Sur_Kind do for wide in ([]bool{true, false}) {
		sur_world_clear()
		g_sur.stay, g_sur.kind, g_sur.clock, g_sur.rise, g_sur.gone = true, k, 30, 0, 0
		g_sur.t = SUR_TIMES[k].lead - 1
		c := &g_sur.frame.common
		c.sheet = wide ? {244, 8, 1028, 784} : {252, 8, 500, 544}
		c.box = wide ? {440, 340, 640, 52} : {284, 210, 436, 52}
		c.mail, c.mail_rect = {}, {}
		for frame in 0 ..< 200 {
			clear(&g_sur.draws)
			clear(&g_sur.inst)
			g_sur.rise = min(f32(frame) / 66, 1)
			g_sur.caret = c.box.x + 40 + f32(frame)
			if frame > 90 && frame % 7 == 0 do g_sur.typed += 1
			sur_step(1.0 / 60)
			for x in g_sur.inst do if math.is_nan(x) || math.is_inf(x) do testing.fail_now(t, "not a number")
			boxes := 0
			for d in g_sur.draws {
				for row in d.k do for x in row do if math.is_nan(x) || math.is_inf(x) do testing.fail_now(t, "not a number")
				#partial switch d.prog {
				case .Zero_Blob: boxes += 1 // the box is seen through the water
				case .Card, .Flood_Card, .Falls_Card, .Lamp_Box, .Leaf_Note, .Plate:
					testing.expectf(t, d.k[1][3] < 0.5, "%v: a message, and none is sent", k)
					boxes += 1
				case .Lamp_Note, .Sheet, .Word, .Flood_Jet: testing.expectf(t, false, "%v draws %v with no message", k, d.prog)
				}
			}
			testing.expectf(t, boxes > 0, "%v: the composer", k)
			g_sur.clock += 1.0 / 60
		}
		clear(&g_sur.draws)
		clear(&g_sur.inst)
		sur_step(0)
		draws, inst := slice.clone(g_sur.draws[:], context.temp_allocator), slice.clone(g_sur.inst[:], context.temp_allocator)
		clear(&g_sur.draws)
		clear(&g_sur.inst)
		sur_step(0)
		testing.expectf(t, slice.equal(draws, g_sur.draws[:]) && slice.equal(inst, g_sur.inst[:]), "%v stands still", k)
	}
}

// The window narrows while the seeds carry the words, and words that run from the right.
@(test)
test_surprise_words_cut_again :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	quads: [60]Quad
	lay :: proc(quads: []Quad, row: int, flip: bool) {
		for &q, i in quads {
			at := flip ? row - 1 - i % row : i % row
			q = {kind = i % 9 == 0 ? 3 : 1, x = 100 + f32(at) * 8, y = 200 + f32(i / row) * 20 + 4, w = 7, h = 12}
		}
	}
	for flip in ([]bool{false, true}) do for row in ([]int{60, 30, 20}) {
		lay(quads[:], row, flip)
		br := Rect{90, 190, f32(row) * 8 + 20, f32(len(quads) / row) * 20 + 20}
		sur_cut_words(quads[:], br, 100, 200, 20)
		for q in quads {
			n := 0
			for p in g_sur.pieces do if q.x - br.x >= p.x && q.x + q.w - br.x <= p.x + p.w + 0.01 && q.y - br.y >= p.y && q.y + q.h - br.y <= p.y + p.h do n += 1
			testing.expectf(t, n == 1, "%v to a line, flipped %v: a letter in %v pieces", row, flip, n)
		}
	}
}

// Pictures in the box: each has its place on the balloon, those too many share the last, and what only
// scrolled out of the box, an emoji or a letter has none.
@(test)
test_surprise_finds_the_pictures :: proc(t: ^testing.T) {
	quads: [12]Quad
	for &q, i in quads do q = {kind = 3, x = 100 + f32(i) * 50, y = 300, w = 44, h = 44}
	quads[1].w, quads[1].h = 15, 15 // an emoji
	quads[2].kind = 1
	quads[3].clip_x, quads[3].clip_y, quads[3].clip_w, quads[3].clip_h = 90, 310, 600, 100 // half under the top
	quads[4].clip_x, quads[4].clip_y, quads[4].clip_w, quads[4].clip_h = 90, 400, 600, 100 // out of sight
	out: [SUR_PICS][4]f32
	n: int
	sur_find_pics(quads[:], out[:], &n)
	testing.expect_value(t, n, SUR_PICS)
	testing.expect_value(t, out[0], [4]f32{100, 300, 44, 44})
	testing.expect_value(t, out[1], [4]f32{250, 310, 44, 34})
	testing.expect_value(t, out[5], [4]f32{500, 300, 194, 44}) // the last four
	sur_find_pics(quads[1:3], out[:], &n)
	testing.expect_value(t, n, 0)
}

// The number a picture has in the words goes with what it stands on.
@(test)
test_surprise_words_keep_a_pictures_number :: proc(t: ^testing.T) {
	sur_test_reset()
	defer sur_test_reset(true)
	quads := [4]Quad{{kind = 0, x = 100, y = 203, w = 16, h = 14}, {kind = 1, x = 105, y = 204, w = 6, h = 12}, {kind = 1, x = 120, y = 204, w = 7, h = 12}, {kind = 1, x = 128, y = 204, w = 7, h = 12}}
	sur_cut_words(quads[:], {90, 190, 60, 40}, 100, 200, 20)
	testing.expect_value(t, len(g_sur.pieces), 3)
	p := g_sur.pieces[0]
	testing.expect(t, p.x <= 10 && p.x + p.w >= 26, "all of it in one piece")
}
