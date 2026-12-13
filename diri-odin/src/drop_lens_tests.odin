package diri

import "core:testing"

@(test)
drop_lens_comes_up_follows_and_relaxes :: proc(t: ^testing.T) {
	l: Drop_Lens
	pane := Rect{0, 0, 400, 760}
	testing.expect(t, !drop_lens_step(&l, false, 10, 10, pane, 1.0 / 60), "no drag, nothing")
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Off)

	testing.expect(t, drop_lens_step(&l, true, 100, 120, pane, 1.0 / 60), "coming up")
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Hover)
	testing.expect(t, l.show > 0 && l.show < 0.5)
	for _ in 0 ..< 30 do _ = drop_lens_step(&l, true, 140, 160, pane, 1.0 / 60)
	testing.expect_value(t, l.show, f32(1))
	testing.expect(t, !drop_lens_step(&l, true, 150, 170, pane, 1.0 / 60), "at rest it asks for no frames")
	testing.expect(t, l.x == 150 && l.y == 170, "follows the pointer exactly")

	// Over something that refuses the drop, or out of the window: it relaxes, then is gone.
	testing.expect(t, drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60))
	testing.expect(t, l.x == 150 && l.y == 170, "relaxes where it was")
	frames := 1
	for drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60) do frames += 1
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Off)
	testing.expect(t, frames < 30, "gone within half a second")
	f := drop_lens_fill(&l, {1, 1, 1, 1})
	testing.expect_value(t, f.on, i32(0))
}

@(test)
drop_lens_ripple_settles_flat :: proc(t: ^testing.T) {
	l: Drop_Lens
	pane := Rect{0, 0, 400, 760}
	drop_lens_on_drop(&l, 10, 10)
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Off) // no lens, no ripple
	for _ in 0 ..< 30 do _ = drop_lens_step(&l, true, 200, 300, pane, 1.0 / 60)
	drop_lens_on_drop(&l, 210, 310)
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Settle)
	f := drop_lens_fill(&l, {1, 1, 1, 0.5})
	testing.expect(t, f.x == 210 && f.y == 310, "the ripple starts where the files landed")
	testing.expect(t, abs(f.bulge - DROP_LENS_BULGE) < 1e-4 && f.ring_amp > 6)

	// A late dragExited (AppKit's draggingEnded) changes nothing.
	testing.expect(t, drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60))
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Settle)
	for _ in 0 ..< 15 do _ = drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60)
	f = drop_lens_fill(&l, {1, 1, 1, 0.5})
	testing.expect(t, f.bulge < 0.01, "the lens has flattened into the pane")
	testing.expect(t, f.ring_r > DROP_LENS_RADIUS, "the ripple is on its way out")
	prev := f.ring_r
	for drop_lens_step(&l, false, 0, 0, {}, 1.0 / 60) {
		g := drop_lens_fill(&l, {})
		testing.expect(t, g.ring_r >= prev, "the ripple only runs outward")
		prev = g.ring_r
	}
	testing.expect_value(t, l.phase, Drop_Lens_Phase.Off)
}

@(test)
drop_lens_bends_the_composers_chat :: proc(t: ^testing.T) {
	s: Drop_Overlay
	drop_add_surface(&s, .Composer, Rect{20, 600, 360, 120}, 0, 3)
	drop_add_surface(&s, .Chat, Rect{0, 0, 400, 760}, 0, 3)
	drop_add_surface(&s, .Terminal, Rect{400, 0, 400, 760}, 1, 4)
	s.payload = Drop_Payload{items = 1, images = 1}
	drop_on_update(&s, 100, 650)
	_ = drop_tick(&s, 1.0 / 60, 0)
	testing.expect_value(t, drop_lens_clip(&s), Rect{0, 0, 400, 760})
	drop_on_update(&s, 500, 100)
	_ = drop_tick(&s, 1.0 / 60, 0)
	testing.expect_value(t, drop_lens_clip(&s), Rect{400, 0, 400, 760})
}
