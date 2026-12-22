package diri

import "core:testing"

@(test)
test_sx_season_is_the_week_of_christmas_where_you_are :: proc(t: ^testing.T) {
	at :: proc(y, m, d, sec: i64) -> i64 {return sched_days_from_civil(y, m, d) * 86400 + sec}
	testing.expect(t, !sx_season(at(2026, 12, 19, 86399), 0))
	testing.expect(t, sx_season(at(2026, 12, 20, 0), 0))
	testing.expect(t, sx_season(at(2026, 12, 26, 86399), 0))
	testing.expect(t, !sx_season(at(2026, 12, 27, 0), 0))
	testing.expect(t, !sx_season(at(2027, 6, 24, 0), 0))
	// 23:00 on the 19th in London is the 20th in Bucharest; 03:00 on the 27th is still the 26th in New York.
	testing.expect(t, sx_season(at(2026, 12, 19, 23 * 3600), 2 * 3600))
	testing.expect(t, sx_season(at(2026, 12, 27, 3 * 3600), -5 * 3600))
}

// Every other lap ends in a tree that stands whole on the window for a few seconds, its lights on.
// The ice is there for each tree, no moment runs into it, and it is gone again before the next.
@(test)
test_sx_tree_and_ice_take_their_turn :: proc(t: ^testing.T) {
	s := new(Sr_State)
	defer free(s)
	for size in ([4][2]f32{{1280, 800}, {500, 900}, {2560, 1000}, {320, 240}}) {
		w, h := size.x, size.y
		sr_start(s, 11, w, h, true)
		sm: Sm_State
		sm_start(&sm, 11)
		ice: Sx_Ice
		winters, trees, lit: int
		stood, thaw, was: f32
		up: bool // a tree stands
		for f in 0 ..< 60 * 150 {
			sr_step(s, w, h, 1.0 / 60)
			_, moment := sm_step(&sm, w, h, 1.0 / 60, {}, sx_busy(s, &ice))
			had := ice.on
			fx, on := sx_step(&ice, s, w, h, 1.0 / 60)
			if !testing.expectf(t, !(moment && on), "%v: a moment and the ice at %.1f s", size, f32(f) / 60) do return
			if on {
				if !had do winters, was = winters + 1, 0
				testing.expect(t, fx.kind == .Ice && fx.t > was && fx.amt >= 0 && fx.amt <= 1, "it only ever grows older")
				was, thaw = fx.t, fx.front_out
			} else if had {
				testing.expect(t, thaw > 0.98, "it goes once thawed")
				testing.expect(t, was < 32, "it doesn't outstay")
			}
			stands := false
			for &l in s.laps {
				if !l.tree || s.head < l.hold_till - SR_HOLD / SR_DS + 2 || s.head > l.hold_till do continue
				if !up do trees += 1
				stands = true
				testing.expect(t, on, "the window is frozen while the tree stands")
				testing.expect(t, s.cam.chase < 0.01, "and seen from above")
				stood += 1.0 / 60
				for i := 0;; i += 1 {
					u, _, bright := sx_bulb(s, &l, i, 0) or_break
					p := s.ring[int(u) % SR_RING].p
					testing.expectf(t, abs(p.x - SR_CX) < s.view.x * 0.5 && abs(p.z - SR_CZ) < s.view.y * 0.5, "%v: light %d is off the window at %v", size, i, p)
					testing.expect(t, bright > 0.5)
					lit = max(lit, i + 1)
				}
			}
			up = stands
		}
		testing.expectf(t, trees >= 2 && (winters == trees || winters == trees + 1), "%v: %d winters, %d trees", size, winters, trees)
		testing.expectf(t, stood / f32(trees) > 4 && stood / f32(trees) < 7, "%v: each stands %.1f s", size, stood / f32(max(trees, 1)))
		testing.expectf(t, lit > 15, "%v: %d lights", size, lit)
	}
}
