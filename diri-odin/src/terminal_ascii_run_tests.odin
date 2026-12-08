package diri

import "core:math/rand"
import "core:testing"

@(test)
test_ascii_run_matches_per_rune :: proc(t: ^testing.T) {
	// Random screens full of wide chars, wraps and pens; the run writer must leave the same cells,
	// cursor and wrap state as writing the same bytes one rune at a time.
	r := rand.create(7)
	context.random_generator = rand.default_random_generator(&r)
	for trial in 0 ..< 400 {
		a := term_session_create(9, 4)
		b := term_session_create(9, 4)
		defer term_session_destroy(a)
		defer term_session_destroy(b)
		setup: [64]u8
		sn := 0
		for _ in 0 ..< 10 {
			switch rand.int_max(5) {
			case 0: sn += copy(setup[sn:], "中")
			case 1: sn += copy(setup[sn:], "\x1b[31m")
			case 2: sn += copy(setup[sn:], "\r")
			case 3: sn += copy(setup[sn:], "\x1b[A")
			case: setup[sn] = u8('a' + rand.int_max(26)); sn += 1
			}
		}
		if trial % 5 == 0 do sn += copy(setup[sn:], "\x1b[?7l")
		term_feed(a, setup[:sn])
		term_feed(b, setup[:sn])
		run: [30]u8
		rn := 1 + rand.int_max(len(run) - 1)
		for k in 0 ..< rn do run[k] = u8(0x20 + rand.int_max(0x5F))
		term_put_ascii_run(a, run[:rn])
		for c in run[:rn] do term_put_rune(b, rune(c))
		sa, sb := term_active_screen(a), term_active_screen(b)
		testing.expectf(t, sa.cur_x == sb.cur_x && sa.cur_y == sb.cur_y && sa.wrap_next == sb.wrap_next,
			"trial %d cursor (%d,%d,%v) vs (%d,%d,%v)", trial, sa.cur_x, sa.cur_y, sa.wrap_next, sb.cur_x, sb.cur_y, sb.wrap_next)
		for k in 0 ..< len(sa.cells) {
			if sa.cells[k] != sb.cells[k] {
				testing.expectf(t, false, "trial %d cell %d differs: %v vs %v", trial, k, sa.cells[k], sb.cells[k])
				break
			}
		}
		testing.expect_value(t, len(a.sb_lines), len(b.sb_lines))
	}
}
