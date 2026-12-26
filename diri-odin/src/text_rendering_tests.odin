#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"

foreign import text_render_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign text_render_test_lib {
	diri_os_headless_quad_acquire :: proc(out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_submit_async :: proc(slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_finish :: proc(handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
}

// Renders `sample` onto a filled `surface` rect inside a frame whose window backdrop is `frame_bg`,
// and returns the summed effective coverage `sum((out - surface) / (fg - surface))` across the
// strongest colour channel. That cancels foreground/background contrast so the number measures pure
// rasterized stroke weight (identical across themes and backgrounds when glyph_ink matches).
@(private = "file")
tr_measure_cov :: proc(
	t: ^testing.T,
	scale: f32,
	sample: string,
	size_pt: f32,
	style: Font_Style,
	fg, surface, frame_bg: Color,
) -> f64 {
	W :: f32(420)
	H :: f32(44)
	if !testing.expect(t, diri_os_headless_init(scale, 1.0), "Metal headless init") do return 0

	quads: [^]Quad
	qcap: i32
	slot := diri_os_headless_quad_acquire(&quads, &qcap)
	if !testing.expect(t, slot >= 0, "quad slot") do return 0

	dl := Draw_List{quads = quads, cap = qcap, count = 0}
	draw_rect(&dl, Rect{0, 0, W, H}, surface, 0)
	_ = draw_text(&dl, sample, 12, 28, size_pt, fg, style)

	bg := frame_bg
	hnd := diri_os_headless_submit_async(slot, dl.count, W, H, &bg[0])
	if !testing.expect(t, hnd != nil, "headless submit") do return 0

	pw := int(math.round(W * scale))
	ph := int(math.round(H * scale))
	px := make([]u8, pw * ph * 4, context.temp_allocator)
	out_w, out_h: i32
	ok := diri_os_headless_async_finish(hnd, raw_data(px), i32(len(px)), &out_w, &out_h, nil)
	if !testing.expect(t, ok && int(out_w) == pw && int(out_h) == ph, "headless finish") do return 0

	// Pick the channel with the widest fg-to-surface separation.
	dr := f64(fg[0]) - f64(surface[0])
	dg := f64(fg[1]) - f64(surface[1])
	db := f64(fg[2]) - f64(surface[2])
	ch := 2 // BGRA: B=0, G=1, R=2
	s_ch := f64(surface[0])
	delta := dr
	if math.abs(dg) > math.abs(delta) {
		ch = 1
		s_ch = f64(surface[1])
		delta = dg
	}
	if math.abs(db) > math.abs(delta) {
		ch = 0
		s_ch = f64(surface[2])
		delta = db
	}
	if math.abs(delta) < 0.05 do return 0

	// Measure against the quantized surface channel value to avoid background rounding drift.
	s_q := math.round(s_ch * 255.0) / 255.0
	f_q := math.round((s_ch + delta) * 255.0) / 255.0
	d_q := f_q - s_q
	sum: f64 = 0
	for i in 0 ..< (pw * ph) {
		v := f64(px[i * 4 + ch]) / 255.0
		c := (v - s_q) / d_q
		if c > 0 do sum += c
	}
	return sum
}

// Verifies CoreGraphics foreground-luminance font-smoothing tiers across light themes, dark themes,
// syntax/link colours, mixed surfaces (dark terminal in a light window), and 1x vs 2x displays (#1603).
@(test)
test_macos_text_smoothing_tiers :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/text-render-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)

	SAMPLE :: "pub fn delay(try_no: u32) -> Duration"
	light_bg := Color{1, 1, 1, 1}
	code_bg := rgba_hex(0xF7F7F9)
	dark_bg := rgba_hex(0x161617)
	dark_term := rgba_hex(0x1A1A1A)

	// 2x Retina: dark ink < mid tier (light muted, light syntax, dark muted) < light ink.
	cov_l_primary := tr_measure_cov(t, 2.0, SAMPLE, 14.5, .Regular, rgba_hex(0x111111), light_bg, light_bg)
	cov_l_muted   := tr_measure_cov(t, 2.0, SAMPLE, 14.5, .Regular, rgba_hex(0x63636A), light_bg, light_bg)
	cov_l_link    := tr_measure_cov(t, 2.0, SAMPLE, 14.5, .Regular, theme_tok_default(.Link, false), light_bg, light_bg)
	cov_l_str     := tr_measure_cov(t, 2.0, SAMPLE, 12.0, .Mono, theme_tok_default(.Str, false), code_bg, light_bg)
	cov_l_code_dk := tr_measure_cov(t, 2.0, SAMPLE, 12.0, .Mono, rgba_hex(0x111111), code_bg, light_bg)
	cov_d_muted   := tr_measure_cov(t, 2.0, SAMPLE, 14.5, .Regular, rgba_hex(0x8E8E93), dark_bg, dark_bg)
	cov_d_primary := tr_measure_cov(t, 2.0, SAMPLE, 14.5, .Regular, rgba_hex(0xF5F5F7), dark_bg, dark_bg)

	testing.expect(t, cov_l_primary > 500, "rendered primary text must have ink")
	testing.expect(t, cov_d_primary > 500, "rendered dark text must have ink")

	// Mixed surface: light grey on a dark terminal inside a light window must match a dark window.
	cov_mixed_light_win := tr_measure_cov(t, 2.0, SAMPLE, 14.0, .Mono, rgba_hex(0xAAAAAA), dark_term, light_bg)
	cov_mixed_dark_win  := tr_measure_cov(t, 2.0, SAMPLE, 14.0, .Mono, rgba_hex(0xAAAAAA), dark_term, dark_bg)
	testing.expectf(
		t,
		math.abs(cov_mixed_light_win - cov_mixed_dark_win) < 1.0,
		"dark terminal text should not change weight with window chrome: light_win=%.2f dark_win=%.2f",
		cov_mixed_light_win,
		cov_mixed_dark_win,
	)

	// When macOS font smoothing is enabled (default), light ink is ~10-12% heavier than dark ink
	// and mid-luminance colours sit cleanly between them.
	if cov_d_primary > cov_l_primary * 1.04 {
		testing.expectf(
			t,
			cov_l_muted > cov_l_primary * 1.03 && cov_l_muted < cov_d_primary * 0.98,
			"light muted (#63636A) should use mid smoothing tier: primary=%.1f muted=%.1f dark_primary=%.1f",
			cov_l_primary,
			cov_l_muted,
			cov_d_primary,
		)
		testing.expectf(
			t,
			cov_l_link > cov_l_primary * 1.03 && cov_l_link < cov_d_primary * 0.98,
			"light link should use mid smoothing tier: primary=%.1f link=%.1f dark_primary=%.1f",
			cov_l_primary,
			cov_l_link,
			cov_d_primary,
		)
		testing.expectf(
			t,
			cov_l_str > cov_l_code_dk * 1.03,
			"light syntax string should use mid smoothing tier: dark_code=%.1f str=%.1f",
			cov_l_code_dk,
			cov_l_str,
		)
		testing.expectf(
			t,
			cov_d_muted > cov_l_primary * 1.03 && cov_d_muted < cov_d_primary * 0.98,
			"dark muted (#8E8E93) should use mid smoothing tier, not full light ink: primary=%.1f d_muted=%.1f d_primary=%.1f",
			cov_l_primary,
			cov_d_muted,
			cov_d_primary,
		)
		// Light muted and dark muted share the same CoreGraphics tier (Y_lin in [0.125, 0.375)).
		testing.expectf(
			t,
			math.abs(cov_l_muted - cov_d_muted) / cov_l_muted < 0.02,
			"light muted and dark muted should match within 2%%: l_muted=%.1f d_muted=%.1f",
			cov_l_muted,
			cov_d_muted,
		)

		// 1x non-Retina: 5 tiers step cleanly from dark -> muted (0.25) -> secondary (0.50) -> primary (1.00).
		c1_dk   := tr_measure_cov(t, 1.0, SAMPLE, 14.0, .Mono, rgba_hex(0x111111), light_bg, light_bg)
		c1_mut  := tr_measure_cov(t, 1.0, SAMPLE, 14.0, .Mono, rgba_hex(0x8E8E93), dark_bg, dark_bg)
		c1_sec  := tr_measure_cov(t, 1.0, SAMPLE, 14.0, .Mono, rgba_hex(0xBDBDC2), dark_bg, dark_bg)
		c1_pri  := tr_measure_cov(t, 1.0, SAMPLE, 14.0, .Mono, rgba_hex(0xF5F5F7), dark_bg, dark_bg)
		testing.expectf(
			t,
			c1_dk < c1_mut && c1_mut < c1_sec && c1_sec < c1_pri,
			"1x tiers must rise monotonically: dk=%.1f mut=%.1f sec=%.1f pri=%.1f",
			c1_dk,
			c1_mut,
			c1_sec,
			c1_pri,
		)
	}

	// Restore default 2x headless scale for any test running after this one.
	_ = diri_os_headless_init(2.0, 1.0)
}
