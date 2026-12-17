package diri

import "core:bytes"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

TEXT_ATLAS :: 2048 // ATLAS_SIZE, platform_macos.m

// Moving the window between a Retina screen and a 1x monitor: every pixel of a letter
// must land on one pixel of the screen it is on. DIRI_TEXT_PNG=<dir> keeps the pictures.
@(test)
test_text_redrawn_for_another_screen :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // one quad buffer and one glyph atlas for every drawing test
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	W :: 420
	H :: 190
	shot :: proc(t: ^testing.T, scale: f32, name: string) -> []u8 {
		if !testing.expect(t, diri_os_headless_init(scale, 1.0), "Metal headless") do return nil
		diri_os_headless_frame_tick()
		qcap: i32
		qp := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = qp, cap = qcap}
		th := theme_build(.Neutral, true, false)
		lines := [?]string{"Search folders on this Mac…", "surface  ~/fun/surface", "brainmaxxing  ~/fun/brainmaxxing", "Asking why the padding and styling", "Diri iPhone Overhaul Kickoff"}
		for s, i in lines {
			y := 24.0 + f32(i) * 24.0
			draw_text(&dl, s, 16.5, y, 13.0, th.text)
			draw_text(&dl, s, 250.3, y + 0.5, 12.0, th.text)
		}
		draw_text(&dl, "One test will check that rule for every agent", 16, 160, 13, th.text, .Mono)
		dir := os.get_env("DIRI_TEXT_PNG", context.temp_allocator)
		path := fmt.tprintf("%s/diri-text-%d-%s.png", len(dir) > 0 ? dir : "/tmp", os.get_pid(), name)
		if len(dir) > 0 do path = fmt.tprintf("%s/%s.png", dir, name)
		for q in dl.quads[:dl.count] {
			if q.kind != 1 do continue
			texels := (q.u1 - q.u0) * TEXT_ATLAS
			if !testing.expectf(t, abs(texels - q.w * scale) < 0.1, "%s: a letter %v pixels wide is drawn %v wide", name, texels, q.w * scale) do break
		}
		bg := [4]f32{0.07, 0.07, 0.07, 1}
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
		if len(dir) == 0 do _ = os.remove(path)
		return data
	}
	defer diri_os_headless_init(2.0, 1.0)
	two := shot(t, 2.0, "2x")
	one := shot(t, 1.0, "1x-after-2x")
	two_again := shot(t, 2.0, "2x-after-1x")
	testing.expect(t, len(one) > 0 && len(two) > len(one), "pictures were made")
	testing.expect(t, bytes.equal(two, two_again), "back on Retina: the same text as before")
}

// A status line recoloured one letter at a time (#1453) is drawn as a different set of runs every
// frame. Each letter must land on the same pixel, at the same subpixel phase, whatever run it is in.
@(test)
test_letters_stay_put_across_runs :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer diri_os_headless_init(2.0, 1.0)
	word := "Thinking"
	for scale in ([]f32{2.0, 1.0}) {
		if !testing.expect(t, diri_os_headless_init(scale, 1.0), "headless") do return
		diri_os_headless_frame_tick()
		qcap: i32
		qp := diri_os_headless_quad_buf(&qcap)
		cell := measure_text("M", 13, .Terminal)
		for x0 in ([]f32{14, 14.3, 15.55, 16.8}) {
			whole := Draw_List{quads = qp, cap = qcap}
			draw_text(&whole, word, x0, 40, 13, {1, 1, 1, 1}, .Terminal)
			run := make([]Quad, whole.count, context.temp_allocator)
			copy(run, whole.quads[:whole.count])
			if !testing.expect_value(t, len(run), len(word)) do return
			for i in 0 ..< len(word) {
				one := Draw_List{quads = qp, cap = qcap}
				draw_text(&one, word[i:i + 1], x0 + f32(i) * cell, 40, 13, {1, 1, 1, 1}, .Terminal)
				if !testing.expect_value(t, one.count, 1) do return
				a, b := run[i], one.quads[0]
				px := proc(q: Quad, s: f32) -> f32 { return math.floor(q.x * s + 0.502) } // shader.metal / quad.shader
				testing.expectf(t, px(a, scale) == px(b, scale) && a.u0 == b.u0, "%vx at %v: %q drawn alone sits at pixel %v (atlas %v), in the run at %v (atlas %v)", scale, x0, word[i:i + 1], px(b, scale), b.u0, px(a, scale), a.u0)
			}
		}
	}
}
