package diri

import "core:testing"

// ── Floating composer ────────────────────────────────────────────────────────
// The conversation scrolls on behind the composer stack (ask card, approvals, queued follow-ups,
// composer) instead of stopping at a hard clip with an empty band above it.
//
//   chat_vp (visible)   the region the reader can use: scroll maths, hit-testing, rail ticks,
//                       search jumps and anchored scroll all keep using it.
//   float clip          chat_vp extended down to the top of the stack. Messages draw here.
//   fade                the last COMPOSER_FLOAT_FADE pt of the clip dissolve into the sheet, so
//                       text reaches the stack's top edge as background, never as a cut line.
//
// Below the stack's top nothing of the conversation draws: the stack sits on plain sheet, so its
// side margins and the margin under the composer stay calm.

COMPOSER_FLOAT_FADE :: f32(32.0)
// Distance between the visible viewport's bottom and the top of the composer stack, as set by the
// layout (12 pt single pane, 10 pt split pane).
COMPOSER_FLOAT_GAP :: f32(12.0)
COMPOSER_FLOAT_GAP_SPLIT :: f32(10.0)
// Split panes end their content 12 pt (not 24) below the last message, so their fade is shorter:
// gap + pad = 22 pt keeps the last message unfaded at max scroll.
COMPOSER_FLOAT_FADE_SPLIT :: f32(22.0)

// Draw clip for messages: the visible viewport extended down to the composer stack's top edge.
chat_float_clip :: proc(vp: Rect, gap: f32 = COMPOSER_FLOAT_GAP) -> Rect {
	return Rect{vp.x, vp.y, vp.w, vp.h + max(0, gap)}
}

// Bottom-edge alpha mask over the float clip: content reaches alpha 0 at the stack's top edge.
// A shader mask rather than a painted gradient: the sheet is translucent over the window glass,
// so no paint colour matches it, and a mismatched one reads as a strip above the composer.
chat_float_fade :: proc(vp: Rect, gap: f32 = COMPOSER_FLOAT_GAP, fade: f32 = COMPOSER_FLOAT_FADE) -> Scroll_Fade {
	c := chat_float_clip(vp, gap)
	size := min(fade, c.h * 0.25)
	if size < 2 do return {}
	return Scroll_Fade{c.y, c.y + c.h, size, 255} // top strength 0, bottom strength 1
}

// Clip and mask the conversation for drawing behind the floating stack. Restore both after the
// messages and before overlays that must stay crisp (scroller, scrollbar, selection bar).
chat_float_push :: proc(dl: ^Draw_List, vp: Rect, gap: f32 = COMPOSER_FLOAT_GAP, fade: f32 = COMPOSER_FLOAT_FADE) -> (old_clip: Rect, old_fade: Scroll_Fade) {
	old_clip = clip_push(dl, chat_float_clip(vp, gap))
	old_fade = dl.fade
	dl.fade = chat_float_fade(vp, gap, fade)
	return
}

// Pointer as seen by the conversation: outside the visible viewport (on the composer stack or the
// strip just above it) the messages behind must not hover or take clicks.
chat_float_mouse :: proc(vp: Rect, mx, my: f32) -> (f32, f32) {
	if rect_contains(vp, mx, my) do return mx, my
	return -1e6, -1e6
}

@(test)
test_composer_float_geometry :: proc(t: ^testing.T) {
	// A 1280x800 sheet: header 52, composer 120 tall with an 18 pt bottom margin, an ask card docked
	// above it. chat_vp ends COMPOSER_FLOAT_GAP above the stack, as main.odin lays it out.
	sheet := Rect{0, 0, 1000, 800}
	hdr_h: f32 = 52
	comp_r := Rect{200, sheet.h - 120 - 18, 600, 120}
	ask_pad: f32 = 140
	stack_top := comp_r.y - ask_pad
	vp := Rect{sheet.x, sheet.y + hdr_h + 1, sheet.w, comp_r.y - ask_pad - (sheet.y + hdr_h + 1) - COMPOSER_FLOAT_GAP}

	clip := chat_float_clip(vp)
	testing.expect_value(t, clip.y + clip.h, stack_top)          // text reaches the stack, not past it
	testing.expect(t, clip.y + clip.h <= comp_r.y, "nothing draws behind the composer")

	// Content height carries the 24 pt bottom pad (main.odin raw_h). At max scroll the last
	// message's bottom must sit fully visible, above the fade and the stack.
	last_bottom_doc: f32 = 5000
	content_h := last_bottom_doc + 24
	max_off := max(0, content_h - vp.h)
	last_bottom_screen := vp.y + last_bottom_doc - max_off
	fade_top := clip.y + clip.h - COMPOSER_FLOAT_FADE
	testing.expect(t, last_bottom_screen <= stack_top - COMPOSER_FLOAT_GAP, "last message clears the stack")
	testing.expect(t, last_bottom_screen <= fade_top, "last message is not faded at max scroll")

	// The mask is opaque above the fade band, gone at the stack's top edge.
	f := chat_float_fade(vp)
	testing.expect_value(t, scroll_fade_alpha_at(fade_top - 1, f), 1)
	testing.expect(t, scroll_fade_alpha_at(stack_top, f) < 0.01, "text is gone at the stack's edge")
	testing.expect_value(t, scroll_fade_alpha_at(vp.y + 1, f), 1) // no fade under the header

	// Split panes use a 10 pt gap and a 12 pt pad.
	pvp := Rect{0, 53, 500, 600}
	pclip := chat_float_clip(pvp, COMPOSER_FLOAT_GAP_SPLIT)
	p_last := pvp.y + pvp.h - 12
	pf := chat_float_fade(pvp, COMPOSER_FLOAT_GAP_SPLIT, COMPOSER_FLOAT_FADE_SPLIT)
	testing.expect_value(t, pf.y1, pclip.y + pclip.h)
	testing.expect(t, p_last <= pf.y1 - pf.size + 0.01, "split last message clears the fade")
	testing.expect_value(t, scroll_fade_alpha_at(p_last, pf), 1)

	// Hit-testing: over the composer, the strip above it, and its side margins the conversation sees
	// no pointer; inside the visible viewport it does.
	in_x, in_y := chat_float_mouse(vp, 500, 300)
	testing.expect(t, in_x == 500 && in_y == 300)
	cx, cy := chat_float_mouse(vp, comp_r.x + 20, comp_r.y + 20)
	testing.expect(t, !rect_contains(vp, cx, cy), "composer area belongs to the composer")
	sx, sy := chat_float_mouse(vp, 40, stack_top - 4)
	testing.expect(t, !rect_contains(vp, sx, sy), "strip above the stack belongs to the stack")
	mx, my := chat_float_mouse(vp, 40, comp_r.y + 60)
	testing.expect(t, !rect_contains(clip, mx, my), "side margin beside the composer is inert")
}
