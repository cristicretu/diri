package diri

import "core:sync"
import "core:testing"

// ── Progressive bottom blur behind the floating chat composer ────────────────
// On every system (composer_blur.metal; plat/blur.shader on Linux and Windows), the scrolling conversation continues past the visible viewport behind the
// floating composer stack and footer down to the bottom of the sheet. Only the bottom strip of
// panes whose messages actually reach the blur band is rendered into a tiny 1x-logical premultiplied
// texture, downsampled to 0.5x, blurred with a separable 17-texel Gaussian, and composited in-place
// inside the single main render pass with a progressive blur ramp and vertical fade into the sheet.
//
// Zero-cost when idle / short chat / scrolled to max bottom / home / terminal / diff / canvas:
// no region is registered, no blur prepasses run, and unused strip textures are released automatically.

COMPOSER_BLUR_MAX            :: 8
COMPOSER_BLUR_OVERSCAN       :: f32(24.0) // capture past transition so vertical Gaussian taps never clip
COMPOSER_BLUR_LEAD           :: f32(20.0) // starts tightly above the composer so the line above stays crisp
COMPOSER_BLUR_LEAD_SPLIT     :: f32(15.0)
COMPOSER_BLUR_TOP_LEAD       :: f32(16.0) // top header progressive blur transition band below header
COMPOSER_BLUR_TOP_LEAD_SPLIT :: f32(12.0)
COMPOSER_BLUR_TOP_MIN_SCROLL :: f32(2.0)  // zero GPU cost when scrolled at top (scroll_y <= 2pt)
COMPOSER_BLUR_TOP_RAMP       :: f32(22.0) // smooth scroll-in ramp from 2pt to 24pt
COMPOSER_BLUR_CROSSFADE      :: f32(10.0) // overlap where 2x sharp fades out and light blur enters
COMPOSER_BLUR_SCALE          :: f32(0.80) // subtle ~3.5pt progressive blur paired with sheet-color wash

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
	bg_rgb:       [3]f32,
	blur_scale:   f32,
	dark_mode:    f32,
	top_strength: f32, // 0 = bottom composer blur; (0..1] = top header progressive blur
	veil:         f32, // > 0: the whole draw rect, evenly blurred and washed, at this opacity
	veil_q0:      i32, // veil: captures [veil_q0, q0) and composites at q0 == q1
}

g_composer_blur_regions: [COMPOSER_BLUR_MAX]Composer_Blur_Region
g_composer_blur_count: int
g_composer_blur_off: bool // renderer "before" comparison and tests

foreign import composer_blur_lib { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign composer_blur_lib {
	diri_os_composer_blur_set     :: proc(regions: ^Composer_Blur_Region, count: i32) ---
	diri_os_composer_blur_release :: proc() ---
	diri_os_composer_blur_bytes   :: proc() -> i32 ---
	diri_os_composer_blur_ready   :: proc() -> bool --- // false: no blur here; Linux and Windows drawing in software
}

composer_blur_frame_begin :: proc() {
	g_composer_blur_count = 0
}

// What was drawn from quad `q0` on is gone: so are the strips made of it.
composer_blur_undraw :: proc(q0: i32) {
	n := 0
	for r in g_composer_blur_regions[:g_composer_blur_count] do if r.q1 <= q0 {
		g_composer_blur_regions[n] = r
		n += 1
	}
	g_composer_blur_count = n
}

composer_blur_frame_end :: proc() {
	if g_composer_blur_count > 0 {
		diri_os_composer_blur_set(&g_composer_blur_regions[0], i32(g_composer_blur_count))
	} else {
		diri_os_composer_blur_set(nil, 0)
	}
}

composer_blur_enabled :: proc(canvas_on: bool = false) -> bool {
	if canvas_on || g_composer_blur_off || skin_is_active_opaque() do return false
	when ODIN_TEST {
		return true
	} else {
		return diri_os_composer_blur_ready()
	}
}

// Solid composer card surface: keeps typing crisp and opaque while floating above the
// progressively blurred and color-faded conversation backdrop.
composer_box_fill :: proc(th: ^Theme, solid_over_blur: bool) -> Color {
	level := th.dark ? 2 : 3
	base := surface_color(th, level)
	if !solid_over_blur do return base
	base[3] = 1.0
	return base
}

composer_box_border :: proc(th: ^Theme, focused, solid_over_blur: bool) -> Color {
	_ = solid_over_blur
	return focused ? (th.dark ? Color{1, 1, 1, 0.13} : Color{0, 0, 0, 0.12}) : th.border
}

// Effective sheet background RGB (sheet surface[1] composited over frame surface[0]) so the
// progressive blur's color gradient blends seamlessly into the sheet in every theme.
composer_blur_bg_rgb :: proc(th: ^Theme) -> [3]f32 {
	s0 := surface_color(th, 0)
	s1 := surface_color(th, 1)
	a := clamp(s1[3], 0.0, 1.0)
	return {
		s1[0] * a + s0[0] * (1.0 - a),
		s1[1] * a + s0[1] * (1.0 - a),
		s1[2] * a + s0[2] * (1.0 - a),
	}
}

COMPOSER_BLUR_EDGE :: f32(1.5) // the sheet's 1pt hairline, and half a point for the blur's soft edge

// Where a blur may draw in `sheet`: inside the hairline round it, so that line runs unbroken past a
// scrolled chat and the pane beside it.
composer_blur_inside :: proc(sheet: Rect) -> [4]f32 {
	e := COMPOSER_BLUR_EDGE
	return {sheet.x + e, sheet.y + e, sheet.w - e * 2, sheet.h - e * 2}
}

// Begins a chat message list draw pass. When composer blur is active, messages clip down to
// `pane_bottom` (and up to `pane_top` when scrolled past COMPOSER_BLUR_TOP_MIN_SCROLL) with no
// alpha mask on blurred edges so the Metal strip passes capture them at full alpha.
composer_blur_chat_push :: proc(
	dl: ^Draw_List,
	vp: Rect,
	pane_bottom: f32,
	canvas_on: bool,
	gap: f32 = COMPOSER_FLOAT_GAP,
	fade: f32 = COMPOSER_FLOAT_FADE,
	pane_top: f32 = -1,
	scroll_y: f32 = 0,
) -> (
	draw_vp: Rect,
	q0: i32,
	old_clip: Rect,
	old_fade: Scroll_Fade,
	using_blur: bool,
	using_top_blur: bool,
) {
	q0 = dl.count
	if !composer_blur_enabled(canvas_on) || pane_bottom <= vp.y + vp.h + 1 {
		old_clip, old_fade = chat_float_push(dl, vp, gap, fade)
		draw_vp = chat_float_clip(vp, gap)
		return
	}
	using_top_blur = pane_top >= 0 && pane_top < vp.y - 1 && scroll_y > COMPOSER_BLUR_TOP_MIN_SCROLL
	top_y := using_top_blur ? pane_top : vp.y
	draw_vp = Rect{vp.x, top_y, vp.w, max(vp.h + (vp.y - top_y), pane_bottom - top_y)}
	old_clip = clip_push(dl, draw_vp)
	old_fade = dl.fade
	if using_top_blur {
		// Both top and bottom strip captures need full alpha; progressive blur handles both edges.
		dl.fade = Scroll_Fade{}
	} else {
		// Top edge fade stays active via toolbar_top_fade when at top; bottom strength is 0.
		fsize := min(fade, vp.h * 0.25)
		dl.fade = fsize >= 2 ? Scroll_Fade{vp.y, draw_vp.y + draw_vp.h, fsize, 0} : Scroll_Fade{}
	}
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
	th: ^Theme,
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
		sheet        = composer_blur_inside(sheet_r),
		sheet_radius = sheet_radius - COMPOSER_BLUR_EDGE,
		stack_y0     = stack_top,
		box_y0       = comp_r.y,
		box_y1       = comp_r.y + box_h,
		crossfade_h  = cross_h,
		bg_rgb       = composer_blur_bg_rgb(th),
		blur_scale   = COMPOSER_BLUR_SCALE,
		dark_mode    = th.dark ? 1.0 : 0.0,
	}
	return reg, true
}

// Builds a top-header progressive blur region when the chat is scrolled past COMPOSER_BLUR_TOP_MIN_SCROLL.
// Zero-cost when scrolled to top (scroll_y <= 2pt), empty, or when pane_top is unset.
composer_blur_top_region_make :: proc(
	q0, q1: i32,
	scroll_y: f32,
	vp, sheet_r: Rect,
	sheet_radius, pane_top, pane_bottom: f32,
	th: ^Theme,
	lead: f32 = COMPOSER_BLUR_TOP_LEAD,
) -> (
	reg: Composer_Blur_Region,
	ok: bool,
) {
	if q1 <= q0 || vp.w < 2 || pane_top < 0 || pane_top >= vp.y - 1 do return {}, false
	if scroll_y <= COMPOSER_BLUR_TOP_MIN_SCROLL do return {}, false
	s := clamp((scroll_y - COMPOSER_BLUR_TOP_MIN_SCROLL) / COMPOSER_BLUR_TOP_RAMP, 0.0, 1.0)
	if s <= 0.001 do return {}, false

	eff_lead := min(lead * s, vp.h * 0.35)
	blur_bot := min(pane_bottom, vp.y + eff_lead)
	draw_h := blur_bot - pane_top
	if draw_h < 2 do return {}, false

	strip_bot := min(pane_bottom, blur_bot + COMPOSER_BLUR_OVERSCAN)
	strip_h := strip_bot - pane_top
	if strip_h < 2 do return {}, false

	cross_h := min(COMPOSER_BLUR_CROSSFADE, max(0, blur_bot - vp.y))
	hdr_mid := pane_top + (vp.y - pane_top) * 0.5

	reg = Composer_Blur_Region{
		q0           = q0,
		q1           = q1,
		strip        = {vp.x, pane_top, vp.w, strip_h},
		draw         = {vp.x, pane_top, vp.w, draw_h},
		sheet        = composer_blur_inside(sheet_r),
		sheet_radius = sheet_radius - COMPOSER_BLUR_EDGE,
		stack_y0     = vp.y,
		box_y0       = pane_top,
		box_y1       = hdr_mid,
		crossfade_h  = cross_h,
		bg_rgb       = composer_blur_bg_rgb(th),
		blur_scale   = COMPOSER_BLUR_SCALE,
		dark_mode    = th.dark ? 1.0 : 0.0,
		top_strength = s,
	}
	return reg, true
}

// Finishes a blurred chat message draw range and registers its top and/or bottom strip regions.
composer_blur_chat_end :: proc(
	dl: ^Draw_List,
	using_blur: bool,
	q0: i32,
	content_bottom_y: f32,
	vp, comp_r, sheet_r: Rect,
	sheet_radius, pane_bottom, stack_top: f32,
	tier: Size_Tier,
	th: ^Theme,
	lead: f32 = COMPOSER_BLUR_LEAD,
	pane_top: f32 = -1,
	scroll_y: f32 = 0,
	top_blur: bool = false,
	top_lead: f32 = COMPOSER_BLUR_TOP_LEAD,
) {
	if !using_blur do return
	if top_blur && g_composer_blur_count < COMPOSER_BLUR_MAX {
		if top_reg, ok := composer_blur_top_region_make(q0, dl.count, scroll_y, vp, sheet_r, sheet_radius, pane_top, pane_bottom, th, top_lead); ok {
			g_composer_blur_regions[g_composer_blur_count] = top_reg
			g_composer_blur_count += 1
		}
	}
	if g_composer_blur_count < COMPOSER_BLUR_MAX {
		if reg, ok := composer_blur_region_make(q0, dl.count, content_bottom_y, vp, comp_r, sheet_r, sheet_radius, pane_bottom, stack_top, tier, th, lead); ok {
			g_composer_blur_regions[g_composer_blur_count] = reg
			g_composer_blur_count += 1
		}
	}
}

COMPOSER_VEIL_SIGMA :: f32(20)

// Blurs everything drawn so far in `sheet`, evenly, and dims it a little: the names of the model picker
// and the permission control stand on it. `k` 0 to 1 brings it in by blurring further, so the page is
// never seen twice. Where there is no blur it only dims. `part`: only that much of the sheet.
// Covers what the composer's row says while a list opens on the same spot.
composer_row_cover :: proc(dl: ^Draw_List, r: Rect, a: f32, th: ^Theme) {
	if skin_is_blades(th) {
		blades_draw_panel(dl, r, th, a)
		return
	}
	bg := composer_blur_bg_rgb(th)
	draw_rect(dl, r, {bg[0], bg[1], bg[2], a})
}

composer_blur_veil :: proc(dl: ^Draw_List, sheet: Rect, k: f32, th: ^Theme, part: Rect = {}) {
	p := part.w > 0 ? part : sheet
	bg := composer_blur_bg_rgb(th)
	if k <= 0.002 || sheet.w < 2 || sheet.h < 2 do return
	if skin_is_blades(th) {
		w, h := blades_window()
		edge := p.x + p.w > w - skin_frame_right(w) - 16
		if edge do p.w = w - p.x // up to the blade on the right, which goes over it again
		old := dl.clip
		if edge do dl.clip = {} // the pane stops short of the blade's bow
		defer dl.clip = old
		defer if edge do skin_draw_frame_right(dl, w, h, th)
		blades_draw_panel(dl, p, th, k, 0.85) // nothing blurs here: no words behind the names, and a ground white reads on
		return
	}
	if !composer_blur_enabled() || g_composer_blur_count >= COMPOSER_BLUR_MAX {
		draw_rect(dl, Rect{p.x + 1, p.y + 1, p.w - 2, p.h - 2}, {bg[0], bg[1], bg[2], (theme_skin(th).opaque_window ? 0.98 : 0.9) * k}, part.w > 0 ? 0 : 13)
		return
	}
	r := [4]f32{p.x, p.y, p.w, p.h}
	g_composer_blur_regions[g_composer_blur_count] = Composer_Blur_Region{
		q0 = dl.count, q1 = dl.count, veil_q0 = 0, veil = k, strip = r, draw = r,
		sheet = composer_blur_inside(sheet),
		sheet_radius = 14 - COMPOSER_BLUR_EDGE, bg_rgb = bg, blur_scale = max(0.5, COMPOSER_VEIL_SIGMA * k), dark_mode = th.dark ? 1 : 0,
	}
	g_composer_blur_count += 1
}

// True when `r` overlaps any active composer blur strip (prevents Core Animation marks from floating
// sharply above the blurred bottom band). What is drawn from quad `from` on: a strip goes in after its
// chat's last quad, so a control drawn later than that is over it.
composer_blur_covers_rect :: proc(r: Rect, from: i32 = 0) -> bool {
	for i in 0 ..< g_composer_blur_count {
		if from > g_composer_blur_regions[i].q1 do continue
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
	dark := theme_dark()
	light := theme_light()
	sheet := Rect{0, 0, 1000, 800}
	comp_r := Rect{200, 662, 600, 120} // box + meta, 18pt bottom margin
	vp := Rect{0, 53, 1000, comp_r.y - 53 - COMPOSER_FLOAT_GAP}
	stack_top := comp_r.y

	// At max scroll, last message sits 24pt above vp bottom = 36pt above stack_top,
	// cleanly above blur_top (stack_top - COMPOSER_BLUR_LEAD): zero GPU blur work.
	last_bottom_at_max := vp.y + vp.h - 24
	_, ok_max := composer_blur_region_make(10, 120, last_bottom_at_max, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, &dark)
	testing.expect(t, !ok_max, "at max scroll no blur region should be registered")

	// Empty / short thread also skips blur.
	_, ok_short := composer_blur_region_make(10, 40, 260, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, &light)
	testing.expect(t, !ok_short, "short chat above blur_top skips blur")

	// Scrolled up so messages extend behind the composer: registers a tightly bounded strip region.
	reg, ok_scrolled := composer_blur_region_make(10, 240, 920, vp, comp_r, sheet, 14, sheet.h, stack_top, .Default, &dark)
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
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	composer_blur_frame_begin()
	defer composer_blur_frame_begin()
	dark := theme_dark()
	sheet := Rect{0, 0, 1000, 800}
	comp_r := Rect{200, 662, 600, 120}
	vp := Rect{0, 53, 1000, comp_r.y - 53 - COMPOSER_FLOAT_GAP}
	reg, ok := composer_blur_region_make(10, 80, 900, vp, comp_r, sheet, 14, sheet.h, comp_r.y, .Default, &dark)
	testing.expect(t, ok)
	g_composer_blur_regions[0] = reg
	g_composer_blur_count = 1

	testing.expect(t, !composer_blur_covers_rect(Rect{220, 200, 16, 16}), "mark in visible chat stays hostable")
	testing.expect(t, composer_blur_covers_rect(Rect{220, comp_r.y + 10, 16, 16}), "mark behind composer is not hoisted above blur")
	testing.expect(t, composer_blur_covers_rect(Rect{220, comp_r.y - 10, 16, 16}), "mark inside transition band is not hoisted above blur")
}

@(test)
test_composer_box_fill_stays_solid_over_blur :: proc(t: ^testing.T) {
	dark := theme_dark()
	light := theme_light()
	df := composer_box_fill(&dark, true)
	lf := composer_box_fill(&light, true)
	testing.expect_value(t, df[3], f32(1.0))
	testing.expect_value(t, lf[3], f32(1.0))
}

@(test)
test_composer_blur_top_header_region :: proc(t: ^testing.T) {
	dark := theme_dark()
	light := theme_light()
	sheet := Rect{0, 8, 1000, 800}
	vp := Rect{0, 53, 1000, 600}

	// Zero-cost when scrolled at top (<= 2pt) or empty quad range.
	_, ok_top0 := composer_blur_top_region_make(10, 120, 0.0, vp, sheet, 14, sheet.y, sheet.y + sheet.h, &dark)
	testing.expect(t, !ok_top0, "scroll_y == 0 skips top header blur")
	_, ok_top2 := composer_blur_top_region_make(10, 120, 2.0, vp, sheet, 14, sheet.y, sheet.y + sheet.h, &light)
	testing.expect(t, !ok_top2, "scroll_y <= 2pt skips top header blur")
	_, ok_empty := composer_blur_top_region_make(10, 10, 120.0, vp, sheet, 14, sheet.y, sheet.y + sheet.h, &dark)
	testing.expect(t, !ok_empty, "empty quad range skips top header blur")

	// Partial scroll ramps in smoothly.
	reg_mid, ok_mid := composer_blur_top_region_make(10, 120, 13.0, vp, sheet, 14, sheet.y, sheet.y + sheet.h, &dark)
	testing.expect(t, ok_mid, "scroll_y > 2pt activates top header blur")
	testing.expect(t, reg_mid.top_strength > 0.4 && reg_mid.top_strength < 0.6, "partial scroll ramps strength smoothly")
	testing.expect_value(t, reg_mid.draw[1], sheet.y)
	testing.expect_value(t, reg_mid.strip[1], sheet.y)

	// Full scroll reaches full strength, tight strip height, and downward overscan.
	reg_full, ok_full := composer_blur_top_region_make(10, 240, 180.0, vp, sheet, 14, sheet.y, sheet.y + sheet.h, &light)
	testing.expect(t, ok_full, "scrolled chat registers full top header blur")
	testing.expect_value(t, reg_full.top_strength, f32(1.0))
	testing.expect_value(t, reg_full.draw[1], sheet.y)
	testing.expect_value(t, reg_full.draw[1] + reg_full.draw[3], vp.y + COMPOSER_BLUR_TOP_LEAD)
	testing.expect_value(t, reg_full.strip[1] + reg_full.strip[3], vp.y + COMPOSER_BLUR_TOP_LEAD + COMPOSER_BLUR_OVERSCAN)
	testing.expect(t, reg_full.strip[3] < 100, "top blur strip stays tiny (~85pt), never full-window")
	testing.expect_value(t, reg_full.stack_y0, vp.y)
	testing.expect_value(t, reg_full.box_y0, sheet.y)
	testing.expect(t, reg_full.box_y1 > sheet.y && reg_full.box_y1 < vp.y, "box_y1 marks header vertical midpoint")

	// The sheet's 1pt hairline is never under the blur.
	testing.expect(t, reg_full.sheet[1] >= sheet.y + 1 && reg_full.sheet[0] >= sheet.x + 1, "blur starts inside the hairline")
	testing.expect(t, reg_full.sheet[1] + reg_full.sheet[3] <= sheet.y + sheet.h - 1, "blur ends inside the hairline")

	// CA mark guard covers marks scrolling behind the top header blur too.
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	composer_blur_frame_begin()
	defer composer_blur_frame_begin()
	g_composer_blur_regions[0] = reg_full
	g_composer_blur_count = 1
	testing.expect(t, composer_blur_covers_rect(Rect{220, sheet.y + 20, 16, 16}), "mark behind top header is not hoisted above blur")
	testing.expect(t, !composer_blur_covers_rect(Rect{220, vp.y + 40, 16, 16}), "mark below top blur stays hostable")
}
