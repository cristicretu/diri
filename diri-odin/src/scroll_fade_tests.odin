package diri

import "core:testing"

@(test)
scroll_fade_strength_ramps_with_distance_from_each_edge :: proc(t: ^testing.T) {
	// 1000pt of content in a 400pt viewport: max scroll 600.
	top, bot := scroll_fade_strengths(0, 1000, 400)
	testing.expect_value(t, top, f32(0)) // at the top: no top fade
	testing.expect_value(t, bot, f32(1))
	top, bot = scroll_fade_strengths(12, 1000, 400)
	testing.expect_value(t, top, f32(0.25)) // linear over the first 48pt
	top, bot = scroll_fade_strengths(300, 1000, 400)
	testing.expect_value(t, top, f32(1))
	testing.expect_value(t, bot, f32(1))
	top, bot = scroll_fade_strengths(576, 1000, 400)
	testing.expect_value(t, bot, f32(0.5))
	top, bot = scroll_fade_strengths(600, 1000, 400)
	testing.expect_value(t, bot, f32(0)) // at the bottom: no bottom fade
	top, bot = scroll_fade_strengths(0, 300, 400)
	testing.expect(t, top == 0 && bot == 0, "content that fits never fades")
}

@(test)
scroll_fade_mask_profile :: proc(t: ^testing.T) {
	vp := Rect{0, 100, 200, 400}
	testing.expect_value(t, scroll_fade_make(vp, 0, 300), Scroll_Fade{}) // nothing to scroll: off

	f := scroll_fade_make(vp, 300, 1000) // mid-list: both edges fully faded
	near :: proc(a, b: f32) -> bool {return abs(a - b) < 0.002}
	testing.expect(t, near(scroll_fade_alpha_at(100, f), 0), "top edge transparent")
	testing.expect(t, near(scroll_fade_alpha_at(124, f), 0.5), "linear halfway")
	testing.expect(t, near(scroll_fade_alpha_at(148, f), 1), "opaque 48pt in")
	testing.expect(t, near(scroll_fade_alpha_at(300, f), 1), "middle untouched")
	testing.expect(t, near(scroll_fade_alpha_at(500, f), 0), "bottom edge transparent")

	f = scroll_fade_make(vp, 0, 1000) // at the top: top crisp, bottom faded
	testing.expect(t, near(scroll_fade_alpha_at(100, f), 1), "top crisp at scroll 0")
	testing.expect(t, near(scroll_fade_alpha_at(500, f), 0), "bottom faded")

	f = scroll_fade_make(vp, 24, 1000) // halfway into the ramp: edge at alpha 0.5
	testing.expect(t, near(scroll_fade_alpha_at(100, f), 0.5), "top edge half strength")
}
