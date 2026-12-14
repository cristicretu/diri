package diri

import "core:testing"

// ── Progressive bottom blur behind the floating chat composer ────────────────
// On macOS (Metal), the scrolling conversation continues past the visible viewport behind the
// floating composer stack and footer down to the bottom of the sheet. Only the bottom strip of
// panes whose messages actually reach the blur band is rendered into a tiny 1x-logical premultiplied
// texture, downsampled to 0.5x, blurred with a separable 17-texel Gaussian, and composited in-place
// inside the single main render pass with a progressive blur ramp and vertical fade into the sheet.
//
// Zero-cost when idle / short chat / scrolled to max bottom / home / terminal / diff / canvas:
// no region is registered, no blur prepasses run, and unused strip textures are released automatically.

COMPOSER_BLUR_MAX          :: 4
COMPOSER_BLUR_OVERSCAN     :: f32(32.0) // capture above blur_top so vertical Gaussian taps never clip
COMPOSER_BLUR_LEAD         :: f32(18.0) // blur begins tightly above stack_top so the line above stays crisp
COMPOSER_BLUR_LEAD_SPLIT   :: f32(14.0)
COMPOSER_BLUR_CROSSFADE    :: f32(10.0) // overlap where 2x sharp fades out and progressive blur enters
COMPOSER_BLUR_FADE_BOX_TOP :: f32(0.76) // blurred chat alpha at top of composer box
COMPOSER_BLUR_FADE_BOX_BOT :: f32(0.52) // blurred chat alpha at bottom of composer box (eases to 0 over footer)
COMPOSER_BLUR_SCALE        :: f32(1.0)  // Gaussian spread multiplier (2-iter ~= 10pt sigma / CSS blur(20px))

// Matches DiriComposerBlurRegion in composer_blur_bridge.h: 4-byte members only, logical points.
Composer_Blur_Region :: struct {
	q0:           i32,
	q1:           i32,
	strip:        [4]f32,
	draw:         [4]f32,
	sheet:        [4]f32,
	sheet_radius: f32,
	stack_y0:     f32,
	box_y0:       f32,
	box_y1:       f32,
	crossfade_h:  f32,
	fade_box_top: f32,
	fade_box_bot: f32,
	blur_scale:   f32,
	dark_mode:    f32,
}

g_composer_blur_regions: [COMPOSER_BLUR_MAX]Composer_Blur_Region
g_composer_blur_count: int
g_composer_blur_off: bool // renderer "before" comparison and tests

when ODIN_OS == .Darwin {
	foreign import composer_blur_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign composer_blur_lib {
		diri_os_composer_blur_set     :: proc(regions: ^Composer_Blur_Region, count: i32) ---
		diri_os_composer_blur_release :: proc() ---
		diri_os_composer_blur_bytes   :: proc() -> i32 ---
		diri_os_composer_blur_ready   :: proc() -> bool ---
	}
}

composer_blur_frame_begin :: proc() {
	g_composer_blur_count = 0
}

composer_blur_frame_end :: proc() {
	when ODIN_OS == .Darwin {
		if g_composer_blur_count > 0 {
			diri_os_composer_blur_set(&g_composer_blur_regions[0], i32(g_composer_blur_count))
		} else {
			diri_os_composer_blur_set(nil, 0)
		}
	}
}

composer_blur_enabled :: proc(canvas_on: bool = false) -> bool {
	if canvas_on || g_composer_blur_off do return false
	when ODIN_OS == .Darwin {
		when ODIN_TEST {
			return true
		} else {
			return diri_os_composer_blur_ready()
		}
	} else {
		return false
	}
}

// Translucent frosted composer card fill when floating over a blurred chat stream; solid fallback
// otherwise (non-Metal platforms, canvas, or before-comparison renders).
composer_box_fill :: proc(th: ^Theme, frosted: bool) -> Color {
	level := th.dark ? 2 : 3
	base := surface_color(th, level)
	if !frosted do return base
	if th.dark {
		// Smoked frosted glass so blurred content softly breathes behind the pill.
		c := mix_rgb(base, surface_color(th, 3), 0.36, 1.0)
		c[3] = 0.60
		return c
	}
	base[3] = 0.66
	return base
}

composer_box_border :: proc(th: ^Theme, focused, frosted: bool) -> Color {
	if !frosted {
		return focused ? (th.dark ? Color{1, 1, 1, 0.13} : Color{0, 0, 0, 0.12}) : th.border
	}
	if th.dark {
		return focused ? Color{1, 1, 1, 0.14} : Color{1, 1, 1, 0.095}
	}
	return focused ? Color{0, 0, 0, 0.10} : Color{0, 0, 0, 0.07}
}

// Begins a chat message list draw pass. When composer blur is active, messages clip all the way to
// `pane_bottom` with no bottom alpha mask (the Metal strip pass captures them crisp and the main
// pass cuts & composites the progressive blur). Otherwise delegates to chat_float_push.
composer_blur_chat_push :: proc(
	dl: ^Draw_List,
	vp: Rect,
	pane_bottom: f32,
	canvas_on: bool,
	gap: f32 = COMPOSER_FLOAT_GAP,
	fade: f32 = COMPOSER_FLOAT_FADE,
) -> (
	draw_vp: Rect,
	q0: i32,
	old_clip: Rect,
	old_fade: Scroll_Fade,
	using_blur: bool,
) {
	q0 = dl.count
	if !composer_blur_enabled(canvas_on) || pane_bottom <= vp.y + vp.h + 1 {
		old_clip, old_fade = chat_float_push(dl, vp, gap, fade)
		draw_vp = chat_float_clip(vp, gap)
		return
	}
	draw_vp = Rect{vp.x, vp.y, vp.w, max(vp.h, pane_bottom - vp.y)}
	old_clip = clip_push(dl, draw_vp)
	old_fade = dl.fade
	// Top edge fade stays active via toolbar_top_fade; bottom strength is 0 so strip capture is full alpha.
	fsize := min(fade, vp.h * 0.25)
	dl.fade = fsize >= 2 ? Scroll_Fade{vp.y, draw_vp.y + draw_vp.h, fsize, 0} : Scroll_Fade{}
	using_blur = true
	return
}

// Builds a Composer_Blur_Region if `content_bottom_y` actually reaches into the bottom blur band.
composer_blur_region_make :: proc(
	q0, q1: i32,
	content_bottom_y: f32,
	vp, comp_r, sheet_r: Rect,
	sheet_radius, pane_bottom, stack_top: f32,
	tier: Size_Tier,
	dark: bool,
	lead: f32 = COMPOSER_BLUR_LEAD,
) -> (
	reg: Composer_Blur_Region,
	ok: bool,
) {
	if q1 <= q0 || vp.w < 2 || pane_bottom <= vp.y + 2 do return {}, false
	blur_top := clamp(stack_top - lead, vp.y, stack_top)
	if content_bottom_y <= blur_top + 0.5 do return {}, false
	draw_h := pane_bottom - blur_top
	if draw_h < 2 do return {}, false

	strip_y := max(vp.y, blur_top - COMPOSER_BLUR_OVERSCAN)
	strip_h := pane_bottom - strip_y
	if strip_h < 2 do return {}, false

	btn_h := composer_btn_h(tier)
	box_h := max(btn_h + COMPOSER_PAD * 2, comp_r.h - COMPOSER_META_TOTAL)
	cross_h := min(COMPOSER_BLUR_CROSSFADE, max(0, stack_top - blur_top))

	reg = Composer_Blur_Region{
		q0           = q0,
		q1           = q1,
		strip        = {vp.x, strip_y, vp.w, strip_h},
		draw         = {vp.x, blur_top, vp.w, draw_h},
		sheet        = {sheet_r.x, sheet_r.y, sheet_r.w, sheet_r.h},
		sheet_radius = sheet_radius,
		stack_y0     = stack_top,
		box_y0       = comp_r.y,
		box_y1       = comp_r.y + box_h,
		crossfade_h  = cross_h,
		fade_box_top = COMPOSER_BLUR_FADE_BOX_TOP,
		fade_box_bot = COMPOSER_BLUR_FADE_BOX_BOT,
		blur_scale   = COMPOSER_BLUR_SCALE,
		dark_mode    = dark ? 1.0 : 0.0,
	}
	return reg, true
}

// Finishes a blurred chat message draw range and registers its strip region if messages enter it.
composer_blur_chat_end :: proc(
	dl: ^Draw_List,
	using_blur: bool,
	q0: i32,
	content_bottom_y: f32,
	vp, comp_r, sheet_r: Rect,
	sheet_radius, pane_bottom, stack_top: f32,
	tier: Size_Tier,
	dark: bool,
	lead: f32 = COMPOSER_BLUR_LEAD,
) {
	if !using_blur || g_composer_blur_count >= COMPOSER_BLUR_MAX do return
	reg, ok := composer_blur_region_make(q0, dl.count, content_bottom_y, vp, comp_r, sheet_r, sheet_radius, pane_bottom, stack_top, tier, dark, lead)
	if !ok do return
	g_composer_blur_regions[g_composer_blur_count] = reg
	g_composer_blur_count += 1
}

// True when `r` overlaps any active composer blur strip (prevents Core Animation marks from floating
// sharply above the blurred bottom band).
composer_blur_covers_rect :: proc(r: Rect) -> bool {
	for i in 0 ..< g_composer_blur_count {
		d := g_composer_blur_regions[i].draw
		if r.x + r.w > d[0] && r.x < d[0] + d[2] && r.y + r.h > d[1] && r.y < d[1] + d[3] {
			return true
		}
	}
	return false
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_composer_blur_skips_when_content_clears_stack :: proc(t: ^testing.T) {
	sheet := Rect{0, 0, 1000, 800}
	comp_r := Rect{200, 662, 600, 120} // box + meta, 18pt bottom margin
	vp := Rect{0, 53, 1000, comp_r.y - 53 - COMPOSER_FLOAT_GAP}
	stack_top := comp_r.y

	// At max scroll, last message sits 24pt above vp bottom = 36pt above stack_top,
	// cleanly above blur_top (stack_top - 32): zero GPU blur work.
	last_bottom_at_max := vp.y + vp.h - 24
	_, ok_max := composer_blur_region_make(10, 120, last_bottom_at_max, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, true)
	testing.expect(t, !ok_max, "at max scroll no blur region should be registered")

	// Empty / short thread also skips blur.
	_, ok_short := composer_blur_region_make(10, 40, 260, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, false)
	testing.expect(t, !ok_short, "short chat above blur_top skips blur")

	// Scrolled up so messages extend behind the composer: registers a tightly bounded strip region.
	reg, ok_scrolled := composer_blur_region_make(10, 240, 920, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, true)
	testing.expect(t, ok_scrolled, "scrolled chat registers blur strip")
	testing.expect_value(t, reg.q0, i32(10))
	testing.expect_value(t, reg.q1, i32(240))
	testing.expect_value(t, reg.draw[1], stack_top - COMPOSER_BLUR_LEAD)
	testing.expect_value(t, reg.draw[1] + reg.draw[3], sheet.h)
	testing.expect_value(t, reg.strip[1], reg.draw[1] - COMPOSER_BLUR_OVERSCAN)
	testing.expect(t, reg.strip[3] < 240, "strip texture height stays small, never full-window")
	testing.expect_value(t, reg.box_y0, comp_r.y)
	testing.expect(t, reg.box_y1 > reg.box_y0 && reg.box_y1 < comp_r.y + comp_r.h, "box_y1 ends above meta row")
}

@(test)
test_composer_blur_covers_rect_guards_ca_marks :: proc(t: ^testing.T) {
	composer_blur_frame_begin()
	defer composer_blur_frame_begin()
	sheet := Rect{0, 0, 1000, 800}
	comp_r := Rect{200, 662, 600, 120}
	vp := Rect{0, 53, 1000, comp_r.y - 53 - COMPOSER_FLOAT_GAP}
	reg, ok := composer_blur_region_make(10, 80, 900, vp, comp_r, sheet, 14, sheet.h, comp_r.y, .Default, true)
	testing.expect(t, ok)
	g_composer_blur_regions[0] = reg
	g_composer_blur_count = 1

	testing.expect(t, !composer_blur_covers_rect(Rect{220, 200, 16, 16}), "mark in visible chat stays hostable")
	testing.expect(t, composer_blur_covers_rect(Rect{220, comp_r.y + 10, 16, 16}), "mark behind composer is not hoisted above blur")
	testing.expect(t, composer_blur_covers_rect(Rect{220, comp_r.y - 10, 16, 16}), "mark inside transition band is not hoisted above blur")
}

@(test)
test_composer_box_fill_frosted_vs_solid :: proc(t: ^testing.T) {
	dark := theme_dark()
	light := theme_light()
	df := composer_box_fill(&dark, true)
	ds := composer_box_fill(&dark, false)
	lf := composer_box_fill(&light, true)
	ls := composer_box_fill(&light, false)
	testing.expect(t, df[3] < ds[3] && df[3] >= 0.55 && df[3] <= 0.78, "dark frosted composer is translucent yet legible")
	testing.expect(t, lf[3] < ls[3] && lf[3] >= 0.60 && lf[3] <= 0.80, "light frosted composer is translucent yet legible")
}
